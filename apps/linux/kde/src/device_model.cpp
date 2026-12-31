#include "device_model.hpp"

#include "input_map.hpp"

#include <QJsonObject>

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

bool DeviceModel::updateDeviceMeta(
    const QString& serial,
    const QString& hwSerial,
    int batteryLevel,
    bool batteryCharging
) {
    for (int i = 0; i < entries_.size(); ++i) {
        auto& e = entries_[i];
        if (e.serial != serial) {
            continue;
        }
        bool changed = false;
        if (!hwSerial.isEmpty() && e.hardwareSerial != hwSerial) {
            e.hardwareSerial = hwSerial;
            changed = true;
        }
        if (batteryLevel >= 0 && (e.batteryLevel != batteryLevel || e.batteryCharging != batteryCharging)) {
            e.batteryLevel = batteryLevel;
            e.batteryCharging = batteryCharging;
            changed = true;
        }
        if (changed) {
            const QModelIndex idx = index(i, 0);
            emit dataChanged(idx, idx, {HardwareSerialRole, BatteryLevelRole, BatteryChargingRole});
        }
        return changed;
    }
    return false;
}

const DeviceEntry* DeviceModel::entryAt(int row) const {
    if (row < 0 || row >= entries_.size()) {
        return nullptr;
    }
    return &entries_.at(row);
}

QVector<DeviceEntry> DeviceModel::fromCoreJsonArray(const QJsonArray& devices) {
    QVector<DeviceEntry> out;
    out.reserve(devices.size());
    for (const auto& item : devices) {
        if (!item.isObject()) {
            continue;
        }
        const QJsonObject obj = item.toObject();
        const QString serial = obj.value(QStringLiteral("serial")).toString();
        if (serial.isEmpty()) {
            continue;
        }
        const QString state = obj.value(QStringLiteral("state")).toString(QStringLiteral("offline"));
        const bool online = obj.value(QStringLiteral("online")).toBool(false);
        QString displayName = obj.value(QStringLiteral("display_name")).toString();
        if (displayName.isEmpty()) {
            displayName = serial;
        }
        const bool isWifi = obj.value(QStringLiteral("is_wifi")).toBool(false);
        const bool isEmulator = serial.startsWith(QStringLiteral("emulator-"));
        QString transport;
        if (online) {
            if (isEmulator) {
                transport = QStringLiteral("Emulator");
            } else {
                transport = isWifi ? QStringLiteral("Wi-Fi") : QStringLiteral("USB");
            }
        } else if (state == QStringLiteral("no permissions")) {
            transport = QStringLiteral("No Permissions");
        } else {
            transport = state.left(1).toUpper() + state.mid(1);
        }
        QString hwSerial = obj.value(QStringLiteral("hardware_serial")).toString();
        if (!isValidHardwareSerial(hwSerial)) {
            hwSerial = isValidHardwareSerial(serial) ? serial : QString();
        }
        int batteryLevel = -1;
        bool batteryCharging = false;
        const auto batVal = obj.value(QStringLiteral("battery"));
        if (batVal.isObject()) {
            const auto batObj = batVal.toObject();
            const auto lvlVal = batObj.value(QStringLiteral("level"));
            if (lvlVal.isDouble()) {
                const int lvl = lvlVal.toInt(-1);
                if (lvl >= 0 && lvl <= 100) {
                    batteryLevel = lvl;
                    batteryCharging = batObj.value(QStringLiteral("charging")).toBool(false);
                }
            }
        }
        out.push_back(DeviceEntry{
            .serial = serial,
            .hardwareSerial = hwSerial,
            .displayName = displayName,
            .transportLabel = transport,
            .online = online,
            .resolution = online ? QStringLiteral("Unknown") : state,
            .batteryLevel = batteryLevel,
            .batteryCharging = batteryCharging,
        });
    }
    return out;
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
