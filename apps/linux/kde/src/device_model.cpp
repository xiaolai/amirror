#include "device_model.hpp"

namespace amirror::kde {

DeviceModel::DeviceModel(QObject* parent) : QAbstractListModel(parent) {}

int DeviceModel::rowCount(const QModelIndex& parent) const {
    return parent.isValid() ? 0 : static_cast<int>(entries_.size());
}

QVariant DeviceModel::data(const QModelIndex& index, int role) const {
    if (!index.isValid() || index.row() < 0 || index.row() >= entries_.size()) {
        return {};
    }
    const auto& entry = entries_.at(index.row());
    switch (role) {
        case SerialRole:
            return entry.serial;
        case HardwareSerialRole:
            return entry.hardwareSerial;
        case DisplayNameRole:
        case Qt::DisplayRole:
            return entry.displayName;
        case TransportLabelRole:
            return entry.transportLabel;
        case OnlineRole:
            return entry.online;
        case ResolutionRole:
            return entry.resolution;
        case BatteryLevelRole:
            return entry.batteryLevel;
        case BatteryChargingRole:
            return entry.batteryCharging;
        default:
            return {};
    }
}

QHash<int, QByteArray> DeviceModel::roleNames() const {
    return {
        {SerialRole, "serial"},
        {HardwareSerialRole, "hardwareSerial"},
        {DisplayNameRole, "displayName"},
        {TransportLabelRole, "transportLabel"},
        {OnlineRole, "online"},
        {ResolutionRole, "resolution"},
        {BatteryLevelRole, "batteryLevel"},
        {BatteryChargingRole, "batteryCharging"},
    };
}

void DeviceModel::setDevices(QVector<DeviceEntry> entries) {
    beginResetModel();
    entries_ = std::move(entries);
    endResetModel();
    emit countChanged();
}

const DeviceEntry* DeviceModel::entryAt(int row) const {
    if (row < 0 || row >= entries_.size()) {
        return nullptr;
    }
    return &entries_.at(row);
}

QVector<DeviceEntry> DeviceModel::demoDevices() {
    return {
        DeviceEntry{
            .serial = QStringLiteral("4B190DLHN00214"),
            .hardwareSerial = QStringLiteral("4B190DLHN00214"),
            .displayName = QStringLiteral("Pixel 10a"),
            .transportLabel = QStringLiteral("USB"),
            .online = true,
            .resolution = QStringLiteral("1080 × 2424"),
            .batteryLevel = 84,
            .batteryCharging = true,
        },
        DeviceEntry{
            .serial = QStringLiteral("R3CX402ABCD"),
            .hardwareSerial = QStringLiteral("R3CX402ABCD"),
            .displayName = QStringLiteral("Galaxy S25 Ultra"),
            .transportLabel = QStringLiteral("Wi-Fi"),
            .online = true,
            .resolution = QStringLiteral("1440 × 3120"),
            .batteryLevel = 62,
            .batteryCharging = false,
        },
        DeviceEntry{
            .serial = QStringLiteral("ZY22K98MNP"),
            .hardwareSerial = QStringLiteral("ZY22K98MNP"),
            .displayName = QStringLiteral("Razr 50 Ultra"),
            .transportLabel = QStringLiteral("Offline"),
            .online = false,
            .resolution = QStringLiteral("offline"),
            .batteryLevel = -1,
            .batteryCharging = false,
        },
    };
}

}  // namespace amirror::kde
