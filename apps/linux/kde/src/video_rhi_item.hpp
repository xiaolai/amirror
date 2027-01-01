#pragma once

#include <QColor>
#include <QImage>
#include <QQuickPaintedItem>
#include <QQuickRhiItem>
#include <QSize>
#include <mutex>

namespace amirror::kde {

class VideoRhiItem : public QQuickRhiItem {
    Q_OBJECT
    Q_PROPERTY(QColor backdropColor READ backdropColor WRITE setBackdropColor NOTIFY backdropColorChanged)
    Q_PROPERTY(bool streamActive READ streamActive WRITE setStreamActive NOTIFY streamActiveChanged)
    Q_PROPERTY(bool rhiAvailable READ rhiAvailable NOTIFY rhiAvailableChanged)
    Q_PROPERTY(bool hasFrame READ hasFrame NOTIFY hasFrameChanged)
    Q_PROPERTY(int frameWidth READ frameWidth NOTIFY hasFrameChanged)
    Q_PROPERTY(int frameHeight READ frameHeight NOTIFY hasFrameChanged)

public:
    explicit VideoRhiItem(QQuickItem* parent = nullptr);

    QQuickRhiItemRenderer* createRenderer() override;

    QColor backdropColor() const { return backdropColor_; }
    void setBackdropColor(const QColor& c);

    bool streamActive() const { return streamActive_; }
    void setStreamActive(bool active);

    bool rhiAvailable() const;
    bool hasFrame() const { return hasFrame_; }
    int frameWidth() const { return frameSize_.width(); }
    int frameHeight() const { return frameSize_.height(); }

    Q_INVOKABLE void presentFrame(const QImage& bgraFrame);
    Q_INVOKABLE void clearFrame();

    QImage takePendingFrame(bool* outChanged);

signals:
    void backdropColorChanged();
    void streamActiveChanged();
    void rhiAvailableChanged();
    void hasFrameChanged();
    void pointerInput(int action, int frameW, int frameH, double nx, double ny);
    void scrollInput(int frameW, int frameH, int px, int py, double dx, double dy);
    void displayActionInput(int action);
    void keyInput(int action, int androidKeycode, int metaState);
    void pinchGesture(int phase, double cx, double cy, double factor, int frameW, int frameH);

protected:
    void itemChange(ItemChange change, const ItemChangeData& value) override;
    void mousePressEvent(QMouseEvent* event) override;
    void mouseMoveEvent(QMouseEvent* event) override;
    void mouseReleaseEvent(QMouseEvent* event) override;
    void mouseUngrabEvent() override;
    void wheelEvent(QWheelEvent* event) override;
    void keyPressEvent(QKeyEvent* event) override;
    void keyReleaseEvent(QKeyEvent* event) override;

private:
    QColor backdropColor_{QColor::fromRgb(20, 20, 22)};
    bool streamActive_ = false;
    bool hasFrame_ = false;
    QSize frameSize_{0, 0};
    bool leftDown_ = false;
    double lastNormX_ = 0.5;
    double lastNormY_ = 0.5;

    mutable std::mutex frameMutex_;
    QImage latestFrame_;
    bool frameDirty_ = false;
};

/* Software-scenegraph fallback used strictly when Qt Quick runs without QRhi
 * (e.g. headless QT_QPA_PLATFORM=offscreen). Renders the same FFmpeg-decoded QImage
 * with aspect-fit scaling and forwards identical pointer/scroll/keyboard events. */
class VideoSwItem : public QQuickPaintedItem {
    Q_OBJECT
    Q_PROPERTY(QColor backdropColor READ backdropColor WRITE setBackdropColor NOTIFY backdropColorChanged)
    Q_PROPERTY(bool hasFrame READ hasFrame NOTIFY hasFrameChanged)
    Q_PROPERTY(int frameWidth READ frameWidth NOTIFY hasFrameChanged)
    Q_PROPERTY(int frameHeight READ frameHeight NOTIFY hasFrameChanged)

public:
    explicit VideoSwItem(QQuickItem* parent = nullptr);

    void paint(QPainter* painter) override;

    QColor backdropColor() const { return backdropColor_; }
    void setBackdropColor(const QColor& c);
    bool hasFrame() const { return !frame_.isNull(); }
    int frameWidth() const { return frame_.width(); }
    int frameHeight() const { return frame_.height(); }

    Q_INVOKABLE void presentFrame(const QImage& bgraFrame);
    Q_INVOKABLE void clearFrame();

signals:
    void backdropColorChanged();
    void hasFrameChanged();
    void pointerInput(int action, int frameW, int frameH, double nx, double ny);
    void scrollInput(int frameW, int frameH, int px, int py, double dx, double dy);
    void displayActionInput(int action);
    void keyInput(int action, int androidKeycode, int metaState);
    void pinchGesture(int phase, double cx, double cy, double factor, int frameW, int frameH);

protected:
    void mousePressEvent(QMouseEvent* event) override;
    void mouseMoveEvent(QMouseEvent* event) override;
    void mouseReleaseEvent(QMouseEvent* event) override;
    void mouseUngrabEvent() override;
    void wheelEvent(QWheelEvent* event) override;
    void keyPressEvent(QKeyEvent* event) override;
    void keyReleaseEvent(QKeyEvent* event) override;

private:
    QColor backdropColor_{QColor::fromRgb(20, 20, 22)};
    QImage frame_;
    bool leftDown_ = false;
    double lastNormX_ = 0.5;
    double lastNormY_ = 0.5;
};

/* Runs VideoRhiItem's exact .qsb shaders, QRhiTexture/Sampler/SRB/GraphicsPipeline,
 * and texture upload path against a real hardware GPU (Vulkan or OpenGL/EGL),
 * rejecting software rasterizers, and reads back rendered pixels to verify non-blank
 * color-bar output. */
bool verifyOffscreenRhiGpu(
    const QImage& bgraFrame,
    const QString& readbackPngPath,
    QString* outReceiptJson,
    QString* outError
);

}  // namespace amirror::kde
