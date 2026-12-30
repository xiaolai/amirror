#include "device_model.hpp"

#include <QRegularExpression>
#include <QStringList>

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
        case DisplayNameRole:
        case Qt::DisplayRole:
            return entry.displayName;
        case TransportLabelRole:
            return entry.transportLabel;
        case OnlineRole:
            return entry.online;
        case ResolutionRole:
            return entry.resolution;
        default:
            return {};
    }
}

QHash<int, QByteArray> DeviceModel::roleNames() const {
    return {
        {SerialRole, "serial"},
        {DisplayNameRole, "displayName"},
        {TransportLabelRole, "transportLabel"},
        {OnlineRole, "online"},
        {ResolutionRole, "resolution"},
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

QVector<DeviceEntry> DeviceModel::parseAdbDevices(const QString& output) {
    QVector<DeviceEntry> out;
    const auto lines = output.split(QLatin1Char('\n'), Qt::SkipEmptyParts);
    for (const auto& raw : lines) {
        const QString line = raw.trimmed();
        if (line.isEmpty() || line.startsWith(QStringLiteral("List of devices")) ||
            line.startsWith(QLatin1Char('*'))) {
            continue;
        }
        const auto parts = line.split(QRegularExpression(QStringLiteral("\\s+")), Qt::SkipEmptyParts);
        if (parts.size() < 2) {
            continue;
        }
        const QString serial = parts.at(0);
        QString state = parts.at(1);
        int metaStart = 2;
        if (parts.size() >= 3 && parts.at(1) == QStringLiteral("no") &&
            parts.at(2) == QStringLiteral("permissions")) {
            state = QStringLiteral("no permissions");
            metaStart = 3;
        }
        const bool online = (state == QStringLiteral("device"));
        QString model = serial;
        for (int i = metaStart; i < parts.size(); ++i) {
            const auto& tok = parts.at(i);
            if (tok.startsWith(QStringLiteral("model:"))) {
                QString val = tok.mid(6);
                if (!val.isEmpty()) {
                    model = val.replace(QLatin1Char('_'), QLatin1Char(' '));
                }
            }
        }
        const bool isWifi = serial.contains(QLatin1Char(':')) ||
                            serial.contains(QStringLiteral("_adb-tls-connect"));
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
        out.push_back(DeviceEntry{
            .serial = serial,
            .displayName = model,
            .transportLabel = transport,
            .online = online,
            .resolution = online ? QStringLiteral("Unknown") : state,
        });
    }
    return out;
}

QVector<DeviceEntry> DeviceModel::demoDevices() {
    return {
        DeviceEntry{
            .serial = QStringLiteral("4B190DLHN00214"),
            .displayName = QStringLiteral("Pixel 10a"),
            .transportLabel = QStringLiteral("USB"),
            .online = true,
            .resolution = QStringLiteral("1080 × 2424"),
        },
        DeviceEntry{
            .serial = QStringLiteral("R3CX402ABCD"),
            .displayName = QStringLiteral("Galaxy S25 Ultra"),
            .transportLabel = QStringLiteral("Wi-Fi"),
            .online = true,
            .resolution = QStringLiteral("1440 × 3120"),
        },
        DeviceEntry{
            .serial = QStringLiteral("ZY22K98MNP"),
            .displayName = QStringLiteral("Razr 50 Ultra"),
            .transportLabel = QStringLiteral("Offline"),
            .online = false,
            .resolution = QStringLiteral("offline"),
        },
    };
}

}  // namespace amirror::kde
