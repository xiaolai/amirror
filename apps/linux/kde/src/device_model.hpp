#pragma once

#include <QAbstractListModel>
#include <QJsonArray>
#include <QString>
#include <QVector>

namespace amirror::kde {

struct DeviceEntry {
    QString serial;
    QString hardwareSerial;
    QString displayName;
    QString transportLabel;
    bool online = false;
    QString resolution;
    int batteryLevel = -1;
    bool batteryCharging = false;
};

class DeviceModel final : public QAbstractListModel {
    Q_OBJECT
    Q_PROPERTY(int count READ rowCount NOTIFY countChanged)

public:
    enum Roles {
        SerialRole = Qt::UserRole + 1,
        HardwareSerialRole,
        DisplayNameRole,
        TransportLabelRole,
        OnlineRole,
        ResolutionRole,
        BatteryLevelRole,
        BatteryChargingRole,
    };

    explicit DeviceModel(QObject* parent = nullptr);

    int rowCount(const QModelIndex& parent = QModelIndex()) const override;
    QVariant data(const QModelIndex& index, int role = Qt::DisplayRole) const override;
    QHash<int, QByteArray> roleNames() const override;

    void setDevices(QVector<DeviceEntry> entries);
    bool updateDeviceMeta(const QString& serial, const QString& hwSerial, int batteryLevel, bool batteryCharging);
    const DeviceEntry* entryAt(int row) const;
    static QVector<DeviceEntry> fromCoreJsonArray(const QJsonArray& devices);
    static QVector<DeviceEntry> demoDevices();

signals:
    void countChanged();

private:
    QVector<DeviceEntry> entries_;
};

}  // namespace amirror::kde
