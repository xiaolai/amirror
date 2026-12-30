#pragma once

#include <QColor>
#include <QQuickRhiItem>

namespace amirror::kde {

class VideoRhiItem : public QQuickRhiItem {
    Q_OBJECT
    Q_PROPERTY(QColor backdropColor READ backdropColor WRITE setBackdropColor NOTIFY backdropColorChanged)
    Q_PROPERTY(bool streamActive READ streamActive WRITE setStreamActive NOTIFY streamActiveChanged)

public:
    explicit VideoRhiItem(QQuickItem* parent = nullptr);

    QQuickRhiItemRenderer* createRenderer() override;

    QColor backdropColor() const { return backdropColor_; }
    void setBackdropColor(const QColor& c);

    bool streamActive() const { return streamActive_; }
    void setStreamActive(bool active);

signals:
    void backdropColorChanged();
    void streamActiveChanged();

private:
    QColor backdropColor_{QColor::fromRgb(20, 20, 22)};
    bool streamActive_ = false;
};

}  // namespace amirror::kde
