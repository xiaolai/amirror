#include "video_rhi_item.hpp"

#include <rhi/qrhi.h>

namespace amirror::kde {

namespace {

class VideoRhiRenderer final : public QQuickRhiItemRenderer {
public:
    void initialize(QRhiCommandBuffer*) override {}

    void synchronize(QQuickRhiItem* item) override {
        auto* surface = static_cast<VideoRhiItem*>(item);
        clearColor_ = surface->backdropColor();
    }

    void render(QRhiCommandBuffer* cb) override {
        QRhiResourceUpdateBatch* updates = rhi()->nextResourceUpdateBatch();
        cb->beginPass(renderTarget(), clearColor_, {1.0f, 0}, updates);
        cb->endPass();
    }

private:
    QColor clearColor_{QColor::fromRgb(20, 20, 22)};
};

}  // namespace

VideoRhiItem::VideoRhiItem(QQuickItem* parent) : QQuickRhiItem(parent) {}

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

}  // namespace amirror::kde
