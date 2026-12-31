#include "video_rhi_item.hpp"

#include "input_map.hpp"

#include <QFile>
#include <QKeyEvent>
#include <QMouseEvent>
#include <QPainter>
#include <QQuickWindow>
#include <QSGRendererInterface>
#include <QWheelEvent>
#include <array>
#include <cstring>
#include <memory>
#include <rhi/qrhi.h>
#include <rhi/qshader.h>

namespace amirror::kde {

namespace {

struct Vertex {
    float x;
    float y;
    float u;
    float v;
};

constexpr std::array<Vertex, 4> kQuadVertices = {{
    {-1.0f, -1.0f, 0.0f, 1.0f},
    { 1.0f, -1.0f, 1.0f, 1.0f},
    {-1.0f,  1.0f, 0.0f, 0.0f},
    { 1.0f,  1.0f, 1.0f, 0.0f},
}};

QShader loadShader(const QString& qrcPath) {
    QFile f(qrcPath);
    if (!f.open(QIODevice::ReadOnly)) {
        return {};
    }
    return QShader::fromSerialized(f.readAll());
}

class VideoRhiRenderer final : public QQuickRhiItemRenderer {
public:
    void initialize(QRhiCommandBuffer* cb) override {
        if (initialized_) {
            return;
        }
        auto* dev = rhi();
        if (!dev) {
            return;
        }

        const QShader vert = loadShader(QStringLiteral(":/app/amirror/shaders/shaders/video.vert.qsb"));
        const QShader frag = loadShader(QStringLiteral(":/app/amirror/shaders/shaders/video.frag.qsb"));
        if (!vert.isValid() || !frag.isValid()) {
            qWarning("VideoRhiRenderer: failed to load shaders");
            return;
        }

        vbuf_.reset(dev->newBuffer(QRhiBuffer::Immutable, QRhiBuffer::VertexBuffer, sizeof(kQuadVertices)));
        if (!vbuf_->create()) {
            return;
        }

        ubuf_.reset(dev->newBuffer(QRhiBuffer::Dynamic, QRhiBuffer::UniformBuffer, sizeof(float) * 4));
        if (!ubuf_->create()) {
            return;
        }

        sampler_.reset(dev->newSampler(
            QRhiSampler::Linear,
            QRhiSampler::Linear,
            QRhiSampler::None,
            QRhiSampler::ClampToEdge,
            QRhiSampler::ClampToEdge
        ));
        if (!sampler_->create()) {
            return;
        }

        // Start with a 1x1 transparent dummy texture so SRB is always valid.
        useBgra_ = dev->isTextureFormatSupported(QRhiTexture::BGRA8);
        texFormat_ = useBgra_ ? QRhiTexture::BGRA8 : QRhiTexture::RGBA8;
        texSize_ = QSize(1, 1);
        tex_.reset(dev->newTexture(texFormat_, texSize_, 1));
        if (!tex_->create()) {
            return;
        }

        srb_.reset(dev->newShaderResourceBindings());
        srb_->setBindings({
            QRhiShaderResourceBinding::uniformBuffer(0, QRhiShaderResourceBinding::VertexStage, ubuf_.get()),
            QRhiShaderResourceBinding::sampledTexture(1, QRhiShaderResourceBinding::FragmentStage, tex_.get(), sampler_.get()),
        });
        if (!srb_->create()) {
            return;
        }

        pipeline_.reset(dev->newGraphicsPipeline());
        pipeline_->setTopology(QRhiGraphicsPipeline::TriangleStrip);
        pipeline_->setShaderStages({
            {QRhiShaderStage::Vertex, vert},
            {QRhiShaderStage::Fragment, frag},
        });
        QRhiVertexInputLayout inputLayout;
        inputLayout.setBindings({{sizeof(Vertex)}});
        inputLayout.setAttributes({
            {0, 0, QRhiVertexInputAttribute::Float2, 0},
            {0, 1, QRhiVertexInputAttribute::Float2, 2 * sizeof(float)},
        });
        pipeline_->setVertexInputLayout(inputLayout);
        pipeline_->setShaderResourceBindings(srb_.get());
        pipeline_->setRenderPassDescriptor(renderTarget()->renderPassDescriptor());
        if (!pipeline_->create()) {
            return;
        }

        QRhiResourceUpdateBatch* initBatch = dev->nextResourceUpdateBatch();
        initBatch->uploadStaticBuffer(vbuf_.get(), kQuadVertices.data());
        const uint32_t emptyPx = 0;
        QRhiTextureSubresourceUploadDescription sub(&emptyPx, sizeof(emptyPx));
        QRhiTextureUploadDescription desc(QRhiTextureUploadEntry(0, 0, sub));
        initBatch->uploadTexture(tex_.get(), desc);
        cb->resourceUpdate(initBatch);
        initialized_ = true;
    }

    void synchronize(QQuickRhiItem* item) override {
        auto* surface = static_cast<VideoRhiItem*>(item);
        clearColor_ = surface->backdropColor();
        itemWidth_ = std::max(1.0, surface->width());
        itemHeight_ = std::max(1.0, surface->height());

        bool dirty = false;
        QImage frame = surface->takePendingFrame(&dirty);
        if (dirty) {
            pendingUpload_ = std::move(frame);
            hasPendingUpload_ = true;
        }
        hasFrame_ = surface->hasFrame();
        if (hasFrame_) {
            frameWidth_ = surface->frameWidth();
            frameHeight_ = surface->frameHeight();
        }
    }

    void render(QRhiCommandBuffer* cb) override {
        auto* dev = rhi();
        if (!dev) {
            return;
        }
        QRhiResourceUpdateBatch* updates = dev->nextResourceUpdateBatch();

        if (initialized_ && hasPendingUpload_) {
            hasPendingUpload_ = false;
            if (!pendingUpload_.isNull()) {
                QImage converted = useBgra_
                    ? pendingUpload_.convertToFormat(QImage::Format_ARGB32)
                    : pendingUpload_.convertToFormat(QImage::Format_RGBA8888);
                if (converted.size() != texSize_) {
                    const QSize nextTexSize = converted.size();
                    tex_->setPixelSize(nextTexSize);
                    if (!tex_->create()) {
                        texValid_ = false;
                        srbValid_ = false;
                        qWarning("VideoRhiRenderer: failed to recreate texture");
                    } else {
                        texSize_ = nextTexSize;
                        texValid_ = true;
                        // Rebind SRB after texture recreation.
                        srb_->setBindings({
                            QRhiShaderResourceBinding::uniformBuffer(0, QRhiShaderResourceBinding::VertexStage, ubuf_.get()),
                            QRhiShaderResourceBinding::sampledTexture(1, QRhiShaderResourceBinding::FragmentStage, tex_.get(), sampler_.get()),
                        });
                        srbValid_ = srb_->create();
                        if (!srbValid_) {
                            qWarning("VideoRhiRenderer: failed to recreate SRB");
                        }
                    }
                }
                if (texValid_ && srbValid_) {
                    const int expectedBytes = converted.width() * converted.height() * 4;
                    if (converted.bytesPerLine() != converted.width() * 4) {
                        converted = converted.copy(0, 0, converted.width(), converted.height());
                    }
                    QRhiTextureSubresourceUploadDescription sub(converted.constBits(), static_cast<quint32>(expectedBytes));
                    sub.setDataStride(static_cast<quint32>(converted.bytesPerLine()));
                    QRhiTextureUploadDescription desc(QRhiTextureUploadEntry(0, 0, sub));
                    updates->uploadTexture(tex_.get(), desc);
                }
            }
            pendingUpload_ = {};
        }

        if (initialized_ && hasFrame_ && frameWidth_ > 0 && frameHeight_ > 0) {
            const QRectF fit = aspectFitRect(itemWidth_, itemHeight_, frameWidth_, frameHeight_);
            const float sx = static_cast<float>(fit.width() / itemWidth_);
            const float sy = static_cast<float>(fit.height() / itemHeight_);
            // OpenGL flips Y vs Vulkan/Metal; QRhi handles clip-space via isYUpInNDC.
            const float ySign = dev->isYUpInNDC() ? 1.0f : -1.0f;
            const std::array<float, 4> ubo = {sx, sy * ySign, 0.0f, 0.0f};
            updates->updateDynamicBuffer(ubuf_.get(), 0, sizeof(ubo), ubo.data());
        }

        const QSize outSize = renderTarget()->pixelSize();
        cb->beginPass(renderTarget(), clearColor_, {1.0f, 0}, updates);
        if (initialized_ && texValid_ && srbValid_ && hasFrame_ && frameWidth_ > 0 && frameHeight_ > 0) {
            cb->setGraphicsPipeline(pipeline_.get());
            cb->setViewport(QRhiViewport(0, 0, outSize.width(), outSize.height()));
            cb->setShaderResources(srb_.get());
            const QRhiCommandBuffer::VertexInput vi(vbuf_.get(), 0);
            cb->setVertexInput(0, 1, &vi);
            cb->draw(4);
        }
        cb->endPass();
    }

private:
    bool initialized_ = false;
    bool texValid_ = true;
    bool srbValid_ = true;
    bool useBgra_ = false;
    QRhiTexture::Format texFormat_ = QRhiTexture::RGBA8;
    QColor clearColor_{QColor::fromRgb(20, 20, 22)};
    double itemWidth_ = 1.0;
    double itemHeight_ = 1.0;
    bool hasFrame_ = false;
    int frameWidth_ = 0;
    int frameHeight_ = 0;
    QSize texSize_{1, 1};
    bool hasPendingUpload_ = false;
    QImage pendingUpload_;

    std::unique_ptr<QRhiBuffer> vbuf_;
    std::unique_ptr<QRhiBuffer> ubuf_;
    std::unique_ptr<QRhiSampler> sampler_;
    std::unique_ptr<QRhiTexture> tex_;
    std::unique_ptr<QRhiShaderResourceBindings> srb_;
    std::unique_ptr<QRhiGraphicsPipeline> pipeline_;
};

}  // namespace

VideoRhiItem::VideoRhiItem(QQuickItem* parent) : QQuickRhiItem(parent) {
    setAcceptedMouseButtons(Qt::LeftButton | Qt::MiddleButton | Qt::RightButton);
    setFocus(true);
    setFlag(ItemAcceptsInputMethod, true);
}

QQuickRhiItemRenderer* VideoRhiItem::createRenderer() {
    return new VideoRhiRenderer();
}

void VideoRhiItem::setBackdropColor(const QColor& c) {
    if (backdropColor_ == c) {
        return;
    }
    backdropColor_ = c;
    emit backdropColorChanged();
    update();
}

void VideoRhiItem::setStreamActive(bool active) {
    if (streamActive_ == active) {
        return;
    }
    streamActive_ = active;
    emit streamActiveChanged();
    update();
}

bool VideoRhiItem::rhiAvailable() const {
    auto* win = window();
    if (!win || !win->rendererInterface()) {
        return false;
    }
    const auto api = win->rendererInterface()->graphicsApi();
    return api != QSGRendererInterface::Software && api != QSGRendererInterface::Unknown;
}

void VideoRhiItem::itemChange(ItemChange change, const ItemChangeData& value) {
    QQuickRhiItem::itemChange(change, value);
    if (change == ItemSceneChange) {
        emit rhiAvailableChanged();
    }
}

void VideoRhiItem::presentFrame(const QImage& bgraFrame) {
    if (bgraFrame.isNull() || bgraFrame.width() <= 0 || bgraFrame.height() <= 0) {
        return;
    }
    const QSize nextSize = bgraFrame.size();
    {
        std::lock_guard<std::mutex> guard(frameMutex_);
        latestFrame_ = bgraFrame.copy();
        frameDirty_ = true;
    }
    const bool sizeChanged = (!hasFrame_ || frameSize_ != nextSize);
    hasFrame_ = true;
    frameSize_ = nextSize;
    if (sizeChanged) {
        emit hasFrameChanged();
    }
    update();
}

void VideoRhiItem::clearFrame() {
    {
        std::lock_guard<std::mutex> guard(frameMutex_);
        latestFrame_ = {};
        frameDirty_ = true;
    }
    if (hasFrame_) {
        hasFrame_ = false;
        frameSize_ = QSize(0, 0);
        emit hasFrameChanged();
    }
    update();
}

QImage VideoRhiItem::takePendingFrame(bool* outChanged) {
    std::lock_guard<std::mutex> guard(frameMutex_);
    if (outChanged) {
        *outChanged = frameDirty_;
    }
    if (!frameDirty_) {
        return {};
    }
    frameDirty_ = false;
    return latestFrame_;
}

void VideoRhiItem::mousePressEvent(QMouseEvent* event) {
    forceActiveFocus();
    const auto action = mapMouseButtonAction(event->button());
    if (action == MouseButtonAction::Back) {
        emit displayActionInput(0);
        event->accept();
        return;
    }
    if (action == MouseButtonAction::Home) {
        emit displayActionInput(1);
        event->accept();
        return;
    }
    if (action == MouseButtonAction::Touch && hasFrame_) {
        double nx = 0.0, ny = 0.0;
        if (mapPointerToNormalized(
                event->position().x(),
                event->position().y(),
                width(),
                height(),
                frameSize_.width(),
                frameSize_.height(),
                &nx,
                &ny)) {
            leftDown_ = true;
            emit pointerInput(0, frameSize_.width(), frameSize_.height(), nx, ny);
            event->accept();
            return;
        }
    }
    event->ignore();
}

void VideoRhiItem::mouseMoveEvent(QMouseEvent* event) {
    if (!leftDown_ || !hasFrame_) {
        event->ignore();
        return;
    }
    double nx = 0.0, ny = 0.0;
    if (mapPointerToNormalized(
            event->position().x(),
            event->position().y(),
            width(),
            height(),
            frameSize_.width(),
            frameSize_.height(),
            &nx,
            &ny)) {
        emit pointerInput(2, frameSize_.width(), frameSize_.height(), nx, ny);
        event->accept();
        return;
    }
    event->ignore();
}

void VideoRhiItem::mouseReleaseEvent(QMouseEvent* event) {
    if (event->button() != Qt::LeftButton || !leftDown_) {
        event->ignore();
        return;
    }
    leftDown_ = false;
    if (!hasFrame_) {
        event->ignore();
        return;
    }
    double nx = 0.0, ny = 0.0;
    if (mapPointerToNormalized(
            event->position().x(),
            event->position().y(),
            width(),
            height(),
            frameSize_.width(),
            frameSize_.height(),
            &nx,
            &ny)) {
        emit pointerInput(1, frameSize_.width(), frameSize_.height(), nx, ny);
        event->accept();
        return;
    }
    event->ignore();
}

void VideoRhiItem::wheelEvent(QWheelEvent* event) {
    if (!hasFrame_) {
        event->ignore();
        return;
    }
    double nx = 0.5, ny = 0.5;
    (void)mapPointerToNormalized(
        event->position().x(),
        event->position().y(),
        width(),
        height(),
        frameSize_.width(),
        frameSize_.height(),
        &nx,
        &ny
    );
    const int px = qBound(0, static_cast<int>(std::lround(nx * frameSize_.width())), frameSize_.width() - 1);
    const int py = qBound(0, static_cast<int>(std::lround(ny * frameSize_.height())), frameSize_.height() - 1);
    double sx = 0.0, sy = 0.0;
    const QPoint deg = event->angleDelta();
    mapScrollDelta(deg.x(), deg.y(), &sx, &sy);
    emit scrollInput(frameSize_.width(), frameSize_.height(), px, py, sx, sy);
    event->accept();
}

void VideoRhiItem::keyPressEvent(QKeyEvent* event) {
    const int ak = mapQtKeyToAndroidKeycode(event->key());
    if (ak >= 0) {
        emit keyInput(0, ak, mapQtModifiersToAndroidMeta(event->modifiers()));
        event->accept();
        return;
    }
    event->ignore();
}

void VideoRhiItem::keyReleaseEvent(QKeyEvent* event) {
    const int ak = mapQtKeyToAndroidKeycode(event->key());
    if (ak >= 0) {
        emit keyInput(1, ak, mapQtModifiersToAndroidMeta(event->modifiers()));
        event->accept();
        return;
    }
    event->ignore();
}

VideoSwItem::VideoSwItem(QQuickItem* parent) : QQuickPaintedItem(parent) {
    setAcceptedMouseButtons(Qt::LeftButton | Qt::MiddleButton | Qt::RightButton);
    setFocus(true);
    setRenderTarget(QQuickPaintedItem::Image);
}

void VideoSwItem::setBackdropColor(const QColor& c) {
    if (backdropColor_ == c) {
        return;
    }
    backdropColor_ = c;
    emit backdropColorChanged();
    update();
}

void VideoSwItem::presentFrame(const QImage& bgraFrame) {
    if (bgraFrame.isNull() || bgraFrame.width() <= 0 || bgraFrame.height() <= 0) {
        return;
    }
    const bool wasEmpty = frame_.isNull();
    frame_ = bgraFrame.copy();
    if (wasEmpty) {
        emit hasFrameChanged();
    }
    update();
}

void VideoSwItem::clearFrame() {
    if (frame_.isNull()) {
        return;
    }
    frame_ = {};
    emit hasFrameChanged();
    update();
}

void VideoSwItem::paint(QPainter* painter) {
    if (!painter) {
        return;
    }
    painter->fillRect(boundingRect(), backdropColor_);
    if (frame_.isNull()) {
        return;
    }
    const QRectF fit = aspectFitRect(width(), height(), frame_.width(), frame_.height());
    painter->setRenderHint(QPainter::SmoothPixmapTransform, true);
    painter->drawImage(fit, frame_);
}

void VideoSwItem::mousePressEvent(QMouseEvent* event) {
    forceActiveFocus();
    const auto action = mapMouseButtonAction(event->button());
    if (action == MouseButtonAction::Back) {
        emit displayActionInput(0);
        event->accept();
        return;
    }
    if (action == MouseButtonAction::Home) {
        emit displayActionInput(1);
        event->accept();
        return;
    }
    if (action == MouseButtonAction::Touch && !frame_.isNull()) {
        double nx = 0.0, ny = 0.0;
        if (mapPointerToNormalized(
                event->position().x(), event->position().y(),
                width(), height(), frame_.width(), frame_.height(), &nx, &ny)) {
            leftDown_ = true;
            emit pointerInput(0, frame_.width(), frame_.height(), nx, ny);
            event->accept();
            return;
        }
    }
    event->ignore();
}

void VideoSwItem::mouseMoveEvent(QMouseEvent* event) {
    if (!leftDown_ || frame_.isNull()) {
        event->ignore();
        return;
    }
    double nx = 0.0, ny = 0.0;
    if (mapPointerToNormalized(
            event->position().x(), event->position().y(),
            width(), height(), frame_.width(), frame_.height(), &nx, &ny)) {
        emit pointerInput(2, frame_.width(), frame_.height(), nx, ny);
        event->accept();
        return;
    }
    event->ignore();
}

void VideoSwItem::mouseReleaseEvent(QMouseEvent* event) {
    if (event->button() != Qt::LeftButton || !leftDown_) {
        event->ignore();
        return;
    }
    leftDown_ = false;
    if (frame_.isNull()) {
        event->ignore();
        return;
    }
    double nx = 0.0, ny = 0.0;
    if (mapPointerToNormalized(
            event->position().x(), event->position().y(),
            width(), height(), frame_.width(), frame_.height(), &nx, &ny)) {
        emit pointerInput(1, frame_.width(), frame_.height(), nx, ny);
        event->accept();
        return;
    }
    event->ignore();
}

void VideoSwItem::wheelEvent(QWheelEvent* event) {
    if (frame_.isNull()) {
        event->ignore();
        return;
    }
    double nx = 0.5, ny = 0.5;
    (void)mapPointerToNormalized(
        event->position().x(),
        event->position().y(),
        width(),
        height(),
        frame_.width(),
        frame_.height(),
        &nx,
        &ny
    );
    const int px = qBound(0, static_cast<int>(std::lround(nx * frame_.width())), frame_.width() - 1);
    const int py = qBound(0, static_cast<int>(std::lround(ny * frame_.height())), frame_.height() - 1);
    double sx = 0.0, sy = 0.0;
    mapScrollDelta(event->angleDelta().x(), event->angleDelta().y(), &sx, &sy);
    emit scrollInput(frame_.width(), frame_.height(), px, py, sx, sy);
    event->accept();
}

void VideoSwItem::keyPressEvent(QKeyEvent* event) {
    const int ak = mapQtKeyToAndroidKeycode(event->key());
    if (ak >= 0) {
        emit keyInput(0, ak, mapQtModifiersToAndroidMeta(event->modifiers()));
        event->accept();
        return;
    }
    event->ignore();
}

void VideoSwItem::keyReleaseEvent(QKeyEvent* event) {
    const int ak = mapQtKeyToAndroidKeycode(event->key());
    if (ak >= 0) {
        emit keyInput(1, ak, mapQtModifiersToAndroidMeta(event->modifiers()));
        event->accept();
        return;
    }
    event->ignore();
}

}  // namespace amirror::kde
