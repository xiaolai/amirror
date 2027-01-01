#include "video_rhi_item.hpp"

#include "input_map.hpp"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>
#include <QJsonObject>
#include <QKeyEvent>
#include <QMouseEvent>
#include <QOffscreenSurface>
#include <QPainter>
#include <QQuickWindow>
#include <QSGRendererInterface>
#include <QSet>
#include <QStringList>
#include <QSurfaceFormat>
#include <QVersionNumber>
#include <QWheelEvent>
#include <array>
#include <cstring>
#include <memory>
#include <rhi/qrhi.h>
#if QT_CONFIG(vulkan) && __has_include(<vulkan/vulkan.h>)
#include <QVulkanInstance>
#endif
#include <rhi/qrhi_platform.h>
#include <rhi/qshader.h>

static void initAmirrorVideoShaderResource() {
    Q_INIT_RESOURCE(amirror_video_shaders);
}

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

class VideoRhiPipeline {
public:
    bool init(QRhi* dev, QRhiRenderPassDescriptor* rp, QRhiCommandBuffer* cb, QString* outError = nullptr) {
        if (initialized_) {
            return true;
        }
        if (!dev || !rp || !cb) {
            if (outError) *outError = QStringLiteral("Invalid QRhi initialization arguments.");
            return false;
        }

        const QShader vert = loadShader(QStringLiteral(":/app/amirror/shaders/shaders/video.vert.qsb"));
        const QShader frag = loadShader(QStringLiteral(":/app/amirror/shaders/shaders/video.frag.qsb"));
        if (!vert.isValid() || !frag.isValid()) {
            if (outError) *outError = QStringLiteral("Failed to deserialize embedded video.vert.qsb / video.frag.qsb.");
            return false;
        }

        vbuf_.reset(dev->newBuffer(QRhiBuffer::Immutable, QRhiBuffer::VertexBuffer, sizeof(kQuadVertices)));
        if (!vbuf_->create()) {
            if (outError) *outError = QStringLiteral("QRhi vertex buffer create() failed.");
            return false;
        }

        ubuf_.reset(dev->newBuffer(QRhiBuffer::Dynamic, QRhiBuffer::UniformBuffer, sizeof(float) * 4));
        if (!ubuf_->create()) {
            if (outError) *outError = QStringLiteral("QRhi uniform buffer create() failed.");
            return false;
        }

        sampler_.reset(dev->newSampler(
            QRhiSampler::Linear,
            QRhiSampler::Linear,
            QRhiSampler::None,
            QRhiSampler::ClampToEdge,
            QRhiSampler::ClampToEdge
        ));
        if (!sampler_->create()) {
            if (outError) *outError = QStringLiteral("QRhiSampler::create() failed.");
            return false;
        }

        // Start with a 1x1 transparent dummy texture so SRB is always valid;
        // real video frames trigger the exact same recreate+rebind path on both UI and GPU test.
        useBgra_ = dev->isTextureFormatSupported(QRhiTexture::BGRA8);
        texFormat_ = useBgra_ ? QRhiTexture::BGRA8 : QRhiTexture::RGBA8;
        texSize_ = QSize(1, 1);
        tex_.reset(dev->newTexture(texFormat_, texSize_, 1));
        if (!tex_->create()) {
            if (outError) *outError = QStringLiteral("QRhiTexture (1x1 initial) create() failed.");
            return false;
        }

        srb_.reset(dev->newShaderResourceBindings());
        srb_->setBindings({
            QRhiShaderResourceBinding::uniformBuffer(0, QRhiShaderResourceBinding::VertexStage, ubuf_.get()),
            QRhiShaderResourceBinding::sampledTexture(1, QRhiShaderResourceBinding::FragmentStage, tex_.get(), sampler_.get()),
        });
        if (!srb_->create()) {
            if (outError) *outError = QStringLiteral("QRhiShaderResourceBindings::create() failed.");
            return false;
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
        pipeline_->setRenderPassDescriptor(rp);
        if (!pipeline_->create()) {
            if (outError) *outError = QStringLiteral("QRhiGraphicsPipeline::create() failed.");
            return false;
        }

        QRhiResourceUpdateBatch* initBatch = dev->nextResourceUpdateBatch();
        initBatch->uploadStaticBuffer(vbuf_.get(), kQuadVertices.data());
        const uint32_t emptyPx = 0;
        QRhiTextureSubresourceUploadDescription sub(&emptyPx, sizeof(emptyPx));
        QRhiTextureUploadDescription desc(QRhiTextureUploadEntry(0, 0, sub));
        initBatch->uploadTexture(tex_.get(), desc);
        cb->resourceUpdate(initBatch);
        initialized_ = true;
        return true;
    }

    bool drawFrame(
        QRhi* dev,
        QRhiCommandBuffer* cb,
        QRhiRenderTarget* rt,
        const QColor& clearColor,
        double itemWidth,
        double itemHeight,
        const QImage& pendingUpload,
        bool hasPendingUpload,
        bool hasFrame,
        int frameWidth,
        int frameHeight,
        QRhiResourceUpdateBatch* endPassBatch = nullptr,
        QString* outError = nullptr
    ) {
        if (!dev || !cb || !rt) {
            if (outError) *outError = QStringLiteral("Invalid QRhi draw arguments.");
            return false;
        }
        QRhiResourceUpdateBatch* updates = dev->nextResourceUpdateBatch();
        bool uploadOk = true;

        if (initialized_ && hasPendingUpload && !pendingUpload.isNull()) {
            QImage converted = useBgra_
                ? pendingUpload.convertToFormat(QImage::Format_ARGB32)
                : pendingUpload.convertToFormat(QImage::Format_RGBA8888);
            if (converted.size() != texSize_) {
                const QSize nextTexSize = converted.size();
                tex_->setPixelSize(nextTexSize);
                if (!tex_->create()) {
                    texValid_ = false;
                    srbValid_ = false;
                    uploadOk = false;
                    if (outError) *outError = QStringLiteral("QRhiTexture recreate() failed.");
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
                        uploadOk = false;
                        if (outError) *outError = QStringLiteral("QRhiShaderResourceBindings recreate() failed.");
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

        if (initialized_ && hasFrame && frameWidth > 0 && frameHeight > 0) {
            const QRectF fit = aspectFitRect(itemWidth, itemHeight, frameWidth, frameHeight);
            const float sx = static_cast<float>(fit.width() / itemWidth);
            const float sy = static_cast<float>(fit.height() / itemHeight);
            // OpenGL flips Y vs Vulkan/Metal; QRhi handles clip-space via isYUpInNDC.
            const float ySign = dev->isYUpInNDC() ? 1.0f : -1.0f;
            const std::array<float, 4> ubo = {sx, sy * ySign, 0.0f, 0.0f};
            updates->updateDynamicBuffer(ubuf_.get(), 0, sizeof(ubo), ubo.data());
        }

        const QSize outSize = rt->pixelSize();
        cb->beginPass(rt, clearColor, {1.0f, 0}, updates);
        const bool canDraw = initialized_ && texValid_ && srbValid_ && hasFrame && frameWidth > 0 && frameHeight > 0;
        if (canDraw) {
            cb->setGraphicsPipeline(pipeline_.get());
            cb->setViewport(QRhiViewport(0, 0, outSize.width(), outSize.height()));
            cb->setShaderResources(srb_.get());
            const QRhiCommandBuffer::VertexInput vi(vbuf_.get(), 0);
            cb->setVertexInput(0, 1, &vi);
            cb->draw(4);
        }
        cb->endPass(endPassBatch);
        return uploadOk && (!hasFrame || canDraw);
    }

    QString textureFormatName() const {
        return useBgra_ ? QStringLiteral("BGRA8") : QStringLiteral("RGBA8");
    }

    bool isInitialized() const { return initialized_; }

    void reset() {
        pipeline_.reset();
        srb_.reset();
        tex_.reset();
        sampler_.reset();
        ubuf_.reset();
        vbuf_.reset();
        initialized_ = false;
    }

private:
    bool initialized_ = false;
    bool texValid_ = true;
    bool srbValid_ = true;
    bool useBgra_ = false;
    QRhiTexture::Format texFormat_ = QRhiTexture::RGBA8;
    QSize texSize_{1, 1};

    std::unique_ptr<QRhiBuffer> vbuf_;
    std::unique_ptr<QRhiBuffer> ubuf_;
    std::unique_ptr<QRhiSampler> sampler_;
    std::unique_ptr<QRhiTexture> tex_;
    std::unique_ptr<QRhiShaderResourceBindings> srb_;
    std::unique_ptr<QRhiGraphicsPipeline> pipeline_;
};

class VideoRhiRenderer final : public QQuickRhiItemRenderer {
public:
    void initialize(QRhiCommandBuffer* cb) override {
        if (pipe_.isInitialized()) {
            return;
        }
        QString err;
        if (!pipe_.init(rhi(), renderTarget()->renderPassDescriptor(), cb, &err)) {
            qWarning("VideoRhiRenderer: %s", qPrintable(err));
        }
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
        const bool dirty = hasPendingUpload_;
        QImage upload = dirty ? std::move(pendingUpload_) : QImage();
        hasPendingUpload_ = false;
        (void)pipe_.drawFrame(
            rhi(),
            cb,
            renderTarget(),
            clearColor_,
            itemWidth_,
            itemHeight_,
            upload,
            dirty,
            hasFrame_,
            frameWidth_,
            frameHeight_
        );
    }

private:
    VideoRhiPipeline pipe_;
    QColor clearColor_{QColor::fromRgb(20, 20, 22)};
    double itemWidth_ = 1.0;
    double itemHeight_ = 1.0;
    bool hasFrame_ = false;
    int frameWidth_ = 0;
    int frameHeight_ = 0;
    bool hasPendingUpload_ = false;
    QImage pendingUpload_;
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
            lastNormX_ = nx;
            lastNormY_ = ny;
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
        lastNormX_ = nx;
        lastNormY_ = ny;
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
        lastNormX_ = nx;
        lastNormY_ = ny;
        emit pointerInput(1, frameSize_.width(), frameSize_.height(), nx, ny);
        event->accept();
        return;
    }
    event->ignore();
}

void VideoRhiItem::mouseUngrabEvent() {
    if (!leftDown_) {
        return;
    }
    leftDown_ = false;
    if (hasFrame_ && frameSize_.width() > 0 && frameSize_.height() > 0) {
        emit pointerInput(1, frameSize_.width(), frameSize_.height(), lastNormX_, lastNormY_);
    }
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
    const QPoint deg = event->angleDelta();
    if ((event->modifiers() & Qt::ControlModifier) && deg.y() != 0) {
        const double f = deg.y() > 0 ? 1.15 : 0.87;
        emit pinchGesture(0, nx, ny, 1.0, frameSize_.width(), frameSize_.height()); emit pinchGesture(1, nx, ny, f, frameSize_.width(), frameSize_.height()); emit pinchGesture(2, nx, ny, 1.0, frameSize_.width(), frameSize_.height());
        event->accept(); return;
    }
    double sx = 0.0, sy = 0.0;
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
    const QSize prevSize = frame_.size();
    frame_ = bgraFrame.copy();
    if (prevSize != frame_.size()) {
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
            lastNormX_ = nx;
            lastNormY_ = ny;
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
        lastNormX_ = nx;
        lastNormY_ = ny;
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
        lastNormX_ = nx;
        lastNormY_ = ny;
        emit pointerInput(1, frame_.width(), frame_.height(), nx, ny);
        event->accept();
        return;
    }
    event->ignore();
}

void VideoSwItem::mouseUngrabEvent() {
    if (!leftDown_) {
        return;
    }
    leftDown_ = false;
    if (!frame_.isNull() && frame_.width() > 0 && frame_.height() > 0) {
        emit pointerInput(1, frame_.width(), frame_.height(), lastNormX_, lastNormY_);
    }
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
    if ((event->modifiers() & Qt::ControlModifier) && event->angleDelta().y() != 0) {
        const double f = event->angleDelta().y() > 0 ? 1.15 : 0.87;
        emit pinchGesture(0, nx, ny, 1.0, frame_.width(), frame_.height()); emit pinchGesture(1, nx, ny, f, frame_.width(), frame_.height()); emit pinchGesture(2, nx, ny, 1.0, frame_.width(), frame_.height());
        event->accept(); return;
    }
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

namespace {

bool isSoftwareGpuName(const QString& name) {
    const QString low = name.toLower();
    return low.contains(QStringLiteral("llvmpipe")) ||
           low.contains(QStringLiteral("lavapipe")) ||
           low.contains(QStringLiteral("swiftshader")) ||
           low.contains(QStringLiteral("softpipe")) ||
           low.contains(QStringLiteral("swrast"));
}

QString deviceTypeName(QRhiDriverInfo::DeviceType type) {
    switch (type) {
        case QRhiDriverInfo::IntegratedDevice: return QStringLiteral("IntegratedDevice");
        case QRhiDriverInfo::DiscreteDevice: return QStringLiteral("DiscreteDevice");
        case QRhiDriverInfo::VirtualDevice: return QStringLiteral("VirtualDevice");
        case QRhiDriverInfo::CpuDevice: return QStringLiteral("CpuDevice");
        default: return QStringLiteral("UnknownDevice");
    }
}

struct GpuRhiSession {
    // Declare surfaces/instances BEFORE rhi so C++ reverse destruction destroys rhi first!
#if QT_CONFIG(vulkan) && __has_include(<vulkan/vulkan.h>)
    std::unique_ptr<QVulkanInstance> vkInst;
#endif
#if QT_CONFIG(opengl)
    std::unique_ptr<QOffscreenSurface> glSurface;
#endif
    std::unique_ptr<QRhi> rhi;
    QString backendName;
};

bool createHardwareRhi(GpuRhiSession* out, QString* outDiag) {
    QStringList attempts;

#if QT_CONFIG(vulkan) && __has_include(<vulkan/vulkan.h>)
    {
        auto inst = std::make_unique<QVulkanInstance>();
        inst->setApiVersion(QVersionNumber(1, 1));
        if (inst->create()) {
            QRhiVulkanInitParams params;
            params.inst = inst.get();
            std::unique_ptr<QRhi> dev(QRhi::create(QRhi::Vulkan, &params));
            if (dev) {
                const auto info = dev->driverInfo();
                const QString devName = QString::fromUtf8(info.deviceName);
                if (info.deviceType == QRhiDriverInfo::CpuDevice || isSoftwareGpuName(devName)) {
                    attempts.append(QStringLiteral("Vulkan skipped software device: %1").arg(devName));
                } else {
                    out->vkInst = std::move(inst);
                    out->rhi = std::move(dev);
                    out->backendName = QStringLiteral("Vulkan");
                    return true;
                }
            } else {
                attempts.append(QStringLiteral("Vulkan QRhi::create returned null"));
            }
        } else {
            attempts.append(QStringLiteral("QVulkanInstance::create failed"));
        }
    }
#endif

#if QT_CONFIG(opengl)
    {
        QSurfaceFormat fmt;
        fmt.setDepthBufferSize(24);
        fmt.setStencilBufferSize(8);
        auto surf = std::make_unique<QOffscreenSurface>();
        surf->setFormat(fmt);
        surf->create();
        if (surf->isValid()) {
            QRhiGles2InitParams params;
            params.format = fmt;
            params.fallbackSurface = surf.get();
            std::unique_ptr<QRhi> dev(QRhi::create(QRhi::OpenGLES2, &params));
            if (dev) {
                const auto info = dev->driverInfo();
                const QString devName = QString::fromUtf8(info.deviceName);
                if (info.deviceType == QRhiDriverInfo::CpuDevice || isSoftwareGpuName(devName)) {
                    attempts.append(QStringLiteral("OpenGL skipped software device: %1").arg(devName));
                } else {
                    out->glSurface = std::move(surf);
                    out->rhi = std::move(dev);
                    out->backendName = QStringLiteral("OpenGL");
                    return true;
                }
            } else {
                attempts.append(QStringLiteral("OpenGL QRhi::create returned null"));
            }
        } else {
            attempts.append(QStringLiteral("QOffscreenSurface::create invalid"));
        }
    }
#endif

    if (outDiag) {
        *outDiag = attempts.isEmpty()
            ? QStringLiteral("No GPU QRhi backend enabled in Qt build.")
            : attempts.join(QStringLiteral("; "));
    }
    return false;
}

}  // namespace

bool verifyOffscreenRhiGpu(
    const QImage& bgraFrame,
    const QString& readbackPngPath,
    QString* outReceiptJson,
    QString* outError
) {
    initAmirrorVideoShaderResource();
    if (bgraFrame.isNull() || bgraFrame.width() <= 0 || bgraFrame.height() <= 0) {
        if (outError) *outError = QStringLiteral("Decoded input frame is empty.");
        return false;
    }

    const QShader vert = loadShader(QStringLiteral(":/app/amirror/shaders/shaders/video.vert.qsb"));
    const QShader frag = loadShader(QStringLiteral(":/app/amirror/shaders/shaders/video.frag.qsb"));
    if (!vert.isValid() || !frag.isValid()) {
        if (outError) *outError = QStringLiteral("Failed to deserialize embedded video.vert.qsb / video.frag.qsb.");
        return false;
    }

    GpuRhiSession gpu;
    QString diag;
    if (!createHardwareRhi(&gpu, &diag) || !gpu.rhi) {
        if (outError) *outError = QStringLiteral("No real hardware GPU QRhi available: %1").arg(diag);
        return false;
    }
    QRhi* dev = gpu.rhi.get();
    const auto drv = dev->driverInfo();
    const QString deviceName = QString::fromUtf8(drv.deviceName);
    const QString devType = deviceTypeName(drv.deviceType);

    const QSize frameSize = bgraFrame.size();
    std::unique_ptr<QRhiTexture> rtTex(dev->newTexture(
        QRhiTexture::RGBA8,
        frameSize,
        1,
        QRhiTexture::RenderTarget | QRhiTexture::UsedAsTransferSource
    ));
    if (!rtTex->create()) {
        if (outError) *outError = QStringLiteral("QRhiTexture (render target) create() failed.");
        return false;
    }
    QRhiTextureRenderTargetDescription rtDesc(QRhiColorAttachment(rtTex.get()));
    std::unique_ptr<QRhiTextureRenderTarget> rt(dev->newTextureRenderTarget(rtDesc));
    std::unique_ptr<QRhiRenderPassDescriptor> rp(rt->newCompatibleRenderPassDescriptor());
    rt->setRenderPassDescriptor(rp.get());
    if (!rt->create()) {
        if (outError) *outError = QStringLiteral("QRhiTextureRenderTarget::create() failed.");
        return false;
    }

    // Drive the exact production VideoRhiPipeline (including 1x1 -> frameSize texture recreation & SRB rebind).
    VideoRhiPipeline pipe;
    QRhiCommandBuffer* cb = nullptr;
    if (dev->beginOffscreenFrame(&cb) != QRhi::FrameOpSuccess || !cb) {
        if (outError) *outError = QStringLiteral("QRhi::beginOffscreenFrame failed.");
        return false;
    }
    if (!pipe.init(dev, rp.get(), cb, outError)) {
        dev->endOffscreenFrame();
        return false;
    }
    const QString texFmtName = pipe.textureFormatName();

    QRhiReadbackResult rbResult;
    QRhiResourceUpdateBatch* rbBatch = dev->nextResourceUpdateBatch();
    rbBatch->readBackTexture(QRhiReadbackDescription(rtTex.get()), &rbResult);
    const bool drawOk = pipe.drawFrame(
        dev,
        cb,
        rt.get(),
        QColor::fromRgb(0, 0, 0, 255),
        static_cast<double>(frameSize.width()),
        static_cast<double>(frameSize.height()),
        bgraFrame,
        /*hasPendingUpload=*/true,
        /*hasFrame=*/true,
        frameSize.width(),
        frameSize.height(),
        rbBatch,
        outError
    );
    dev->endOffscreenFrame();
    dev->finish();
    if (!drawOk) {
        pipe.reset();
        rt.reset();
        rp.reset();
        rtTex.reset();
        gpu.rhi.reset();
        return false;
    }

    const int w = rbResult.pixelSize.width();
    const int h = rbResult.pixelSize.height();
    const qsizetype expected = qsizetype(w) * qsizetype(h) * 4;
    if (w != frameSize.width() || h != frameSize.height() || rbResult.data.size() < expected) {
        if (outError) {
            *outError = QStringLiteral("Unexpected readback size %1x%2 (%3 bytes)")
                .arg(w)
                .arg(h)
                .arg(rbResult.data.size());
        }
        return false;
    }

    QImage readback(w, h, QImage::Format_RGBA8888);
    const auto* srcBytes = reinterpret_cast<const uint8_t*>(rbResult.data.constData());
    const bool flipY = dev->isYUpInFramebuffer();
    for (int y = 0; y < h; ++y) {
        const int srcY = flipY ? (h - 1 - y) : y;
        std::memcpy(readback.scanLine(y), srcBytes + qsizetype(srcY) * w * 4, size_t(w) * 4);
    }

    const qsizetype totalPixels = qsizetype(w) * qsizetype(h);
    qsizetype nonzeroPixels = 0;
    qsizetype redCount = 0;
    qsizetype greenCount = 0;
    qsizetype blueCount = 0;
    qsizetype yellowCount = 0;
    qsizetype cyanCount = 0;
    QSet<uint32_t> quantizedColors;
    for (int y = 0; y < h; ++y) {
        const auto* row = readback.constScanLine(y);
        for (int x = 0; x < w; ++x) {
            const uint8_t r = row[x * 4 + 0];
            const uint8_t g = row[x * 4 + 1];
            const uint8_t b = row[x * 4 + 2];
            if (r > 8 || g > 8 || b > 8) {
                nonzeroPixels++;
            }
            if (r > 160 && g < 100 && b < 100) redCount++;
            if (g > 160 && r < 100 && b < 100) greenCount++;
            if (b > 160 && r < 100 && g < 100) blueCount++;
            if (r > 160 && g > 160 && b < 100) yellowCount++;
            if (g > 160 && b > 160 && r < 100) cyanCount++;
            const uint32_t bucket = (uint32_t(r >> 4) << 8) | (uint32_t(g >> 4) << 4) | uint32_t(b >> 4);
            quantizedColors.insert(bucket);
        }
    }

    const bool varianceOk = nonzeroPixels > (totalPixels / 2) &&
                            quantizedColors.size() >= 16 &&
                            redCount > 0 && greenCount > 0 && blueCount > 0 &&
                            yellowCount > 0 && cyanCount > 0;

    if (!readbackPngPath.isEmpty()) {
        QDir().mkpath(QFileInfo(readbackPngPath).dir().absolutePath());
        if (!readback.save(readbackPngPath, "PNG")) {
            if (outError) *outError = QStringLiteral("Failed to save RHI readback PNG: %1").arg(readbackPngPath);
            return false;
        }
    }

    const QJsonObject receipt{
        {QStringLiteral("ok"), varianceOk},
        {QStringLiteral("backend"), gpu.backendName},
        {QStringLiteral("device"), deviceName},
        {QStringLiteral("device_type"), devType},
        {QStringLiteral("tex_format"), texFmtName},
        {QStringLiteral("width"), w},
        {QStringLiteral("height"), h},
        {QStringLiteral("nonzero_pixels"), static_cast<qint64>(nonzeroPixels)},
        {QStringLiteral("total_pixels"), static_cast<qint64>(totalPixels)},
        {QStringLiteral("distinct_color_buckets"), quantizedColors.size()},
        {QStringLiteral("red_pixels"), static_cast<qint64>(redCount)},
        {QStringLiteral("green_pixels"), static_cast<qint64>(greenCount)},
        {QStringLiteral("blue_pixels"), static_cast<qint64>(blueCount)},
        {QStringLiteral("yellow_pixels"), static_cast<qint64>(yellowCount)},
        {QStringLiteral("cyan_pixels"), static_cast<qint64>(cyanCount)},
    };
    if (outReceiptJson) {
        *outReceiptJson = QString::fromUtf8(QJsonDocument(receipt).toJson(QJsonDocument::Compact));
    }
    // Explicitly tear down QRhi resources before QRhi and QOffscreenSurface.
    pipe.reset();
    rt.reset();
    rp.reset();
    rtTex.reset();
    gpu.rhi.reset();
    if (!varianceOk) {
        if (outError) {
            *outError = QStringLiteral("GPU QRhi readback failed pixel/color-bar variance check: %1")
                .arg(QString::fromUtf8(QJsonDocument(receipt).toJson(QJsonDocument::Compact)));
        }
        return false;
    }
    return true;
}

}  // namespace amirror::kde
