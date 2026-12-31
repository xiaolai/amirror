#include "backend.hpp"
#include "spina_tokens.generated.hpp"
#include "video_rhi_item.hpp"

#include <KIconTheme>
#include <KLocalizedString>
#include <QApplication>
#include <QClipboard>
#include <QCommandLineOption>
#include <QCommandLineParser>
#include <QColor>
#include <QImage>
#include <QPalette>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickStyle>
#include <QQuickWindow>
#include <QStyleHints>
#include <QTimer>

namespace {

void applyColorSchemePalette(QApplication& app, const QString& scheme) {
    QPalette pal;
    if (scheme == QStringLiteral("dark")) {
        const QColor bg(QString::fromLatin1(amirror::tokens::kDarkBackground));
        const QColor base(QString::fromLatin1(amirror::tokens::kDarkSurface));
        const QColor alt(QString::fromLatin1(amirror::tokens::kDarkSurfaceElevated));
        const QColor text(QString::fromLatin1(amirror::tokens::kDarkForeground));
        const QColor dim(QString::fromLatin1(amirror::tokens::kDarkForegroundSecondary));
        const QColor accent(QString::fromLatin1(amirror::tokens::kDarkAccent));
        const QColor onAccent(QString::fromLatin1(amirror::tokens::kDarkOnAccent));
        pal.setColor(QPalette::Window, bg);
        pal.setColor(QPalette::WindowText, text);
        pal.setColor(QPalette::Base, base);
        pal.setColor(QPalette::AlternateBase, alt);
        pal.setColor(QPalette::ToolTipBase, alt);
        pal.setColor(QPalette::ToolTipText, text);
        pal.setColor(QPalette::Text, text);
        pal.setColor(QPalette::PlaceholderText, dim);
        pal.setColor(QPalette::Button, alt);
        pal.setColor(QPalette::ButtonText, text);
        pal.setColor(QPalette::Highlight, accent);
        pal.setColor(QPalette::HighlightedText, onAccent);
        pal.setColor(QPalette::Link, accent);
        pal.setColor(QPalette::Mid, QColor(QString::fromLatin1(amirror::tokens::kDarkBorder)));
        app.setPalette(pal);
    } else if (scheme == QStringLiteral("light")) {
        const QColor bg(QString::fromLatin1(amirror::tokens::kLightSurface));
        const QColor base(QString::fromLatin1(amirror::tokens::kLightBackground));
        const QColor alt(QString::fromLatin1(amirror::tokens::kLightSurfaceElevated));
        const QColor text(QString::fromLatin1(amirror::tokens::kLightForeground));
        const QColor dim(QString::fromLatin1(amirror::tokens::kLightForegroundSecondary));
        const QColor accent(QString::fromLatin1(amirror::tokens::kLightAccent));
        const QColor onAccent(QString::fromLatin1(amirror::tokens::kLightOnAccent));
        pal.setColor(QPalette::Window, bg);
        pal.setColor(QPalette::WindowText, text);
        pal.setColor(QPalette::Base, base);
        pal.setColor(QPalette::AlternateBase, bg);
        pal.setColor(QPalette::ToolTipBase, alt);
        pal.setColor(QPalette::ToolTipText, text);
        pal.setColor(QPalette::Text, text);
        pal.setColor(QPalette::PlaceholderText, dim);
        pal.setColor(QPalette::Button, alt);
        pal.setColor(QPalette::ButtonText, text);
        pal.setColor(QPalette::Highlight, accent);
        pal.setColor(QPalette::HighlightedText, onAccent);
        pal.setColor(QPalette::Link, accent);
        pal.setColor(QPalette::Mid, QColor(QString::fromLatin1(amirror::tokens::kLightBorder)));
        app.setPalette(pal);
    }
}

}  // namespace

int main(int argc, char* argv[]) {
    Q_INIT_RESOURCE(amirror_video_shaders);
    KIconTheme::initTheme();
    QApplication app(argc, argv);
    KLocalizedString::setApplicationDomain("amirror");
    app.setApplicationName(QStringLiteral("amirror"));
    app.setApplicationVersion(QStringLiteral("2.0.0-alpha.0"));
    app.setDesktopFileName(QStringLiteral("app.amirror.desktop"));

    if (qEnvironmentVariableIsEmpty("QT_QUICK_CONTROLS_STYLE")) {
        QQuickStyle::setStyle(QStringLiteral("org.kde.desktop"));
    }

    QCommandLineParser parser;
    parser.setApplicationDescription(QStringLiteral("amirror v2 — KDE Plasma native shell"));
    parser.addHelpOption();
    QCommandLineOption demoOpt(QStringLiteral("demo"), QStringLiteral("Populate demo Android devices"));
    QCommandLineOption demoH264Opt(QStringLiteral("demo-h264"), QStringLiteral("Decode real H.264 Annex-B fixture into VideoRhiItem"), QStringLiteral("path"));
    QCommandLineOption pageOpt(QStringLiteral("page"), QStringLiteral("Initial page (devices|settings)"), QStringLiteral("page"), QStringLiteral("devices"));
    QCommandLineOption schemeOpt(QStringLiteral("color-scheme"), QStringLiteral("Force palette (light|dark)"), QStringLiteral("scheme"));
    QCommandLineOption togglesOpt(QStringLiteral("all-toggles-on"), QStringLiteral("Enable all preference toggles"));
    QCommandLineOption widthOpt(QStringLiteral("width"), QStringLiteral("Initial window width"), QStringLiteral("px"), QStringLiteral("1120"));
    QCommandLineOption heightOpt(QStringLiteral("height"), QStringLiteral("Initial window height"), QStringLiteral("px"), QStringLiteral("720"));
    QCommandLineOption selectOpt(QStringLiteral("select-device"), QStringLiteral("Initial device index"), QStringLiteral("idx"), QStringLiteral("0"));
    QCommandLineOption shotOpt(QStringLiteral("screenshot"), QStringLiteral("Capture window PNG and exit"), QStringLiteral("path"));
    parser.addOptions({demoOpt, demoH264Opt, pageOpt, schemeOpt, togglesOpt, widthOpt, heightOpt, selectOpt, shotOpt});
    parser.process(app);

    const QString scheme = parser.value(schemeOpt).toLower();
    bool isDark = (app.styleHints()->colorScheme() == Qt::ColorScheme::Dark);
    if (!scheme.isEmpty()) {
        isDark = (scheme == QStringLiteral("dark"));
        app.styleHints()->setColorScheme(
            isDark ? Qt::ColorScheme::Dark : Qt::ColorScheme::Light
        );
        applyColorSchemePalette(app, scheme);
    }

    qmlRegisterType<amirror::kde::VideoRhiItem>("app.amirror.ui", 1, 0, "VideoRhiItem");
    qmlRegisterType<amirror::kde::VideoSwItem>("app.amirror.ui", 1, 0, "VideoSwItem");

    amirror::kde::AmirrorBackend backend(parser.isSet(demoOpt));
    if (parser.isSet(togglesOpt)) {
        backend.setAllTogglesOn();
    }
    backend.setDarkScheme(isDark);
    if (scheme.isEmpty()) {
        QObject::connect(
            app.styleHints(),
            &QStyleHints::colorSchemeChanged,
            &backend,
            [&backend](Qt::ColorScheme cs) {
                backend.setDarkScheme(cs == Qt::ColorScheme::Dark);
            }
        );
    }
    if (parser.isSet(selectOpt)) {
        bool ok = false;
        const int idx = parser.value(selectOpt).toInt(&ok);
        if (ok) {
            backend.setInitialSelectIndex(idx);
        }
    }

    if (auto* clipboard = app.clipboard()) {
        QObject::connect(clipboard, &QClipboard::dataChanged, &backend, &amirror::kde::AmirrorBackend::onHostClipboardChanged);
    }

    QQmlApplicationEngine engine;
    engine.addImportPath(QStringLiteral(":/"));
    engine.rootContext()->setContextProperty(QStringLiteral("amirrorBackend"), &backend);
    engine.rootContext()->setContextProperty(QStringLiteral("initialPageName"), parser.value(pageOpt).toLower());
    engine.rootContext()->setContextProperty(QStringLiteral("initialWindowWidth"), qMax(480, parser.value(widthOpt).toInt()));
    engine.rootContext()->setContextProperty(QStringLiteral("initialWindowHeight"), qMax(480, parser.value(heightOpt).toInt()));

    const QUrl mainUrl(QStringLiteral("qrc:/app/amirror/ui/qml/Main.qml"));
    QObject::connect(
        &engine,
        &QQmlApplicationEngine::objectCreated,
        &app,
        [mainUrl, &backend](QObject* obj, const QUrl& objUrl) {
            if (!obj && objUrl == mainUrl) {
                QCoreApplication::exit(-1);
                return;
            }
            if (auto* win = qobject_cast<QQuickWindow*>(obj)) {
                QObject::connect(win, &QQuickWindow::activeChanged, &backend, [win, &backend]() {
                    backend.setWindowFocused(win->isActive());
                });
            }
        },
        Qt::QueuedConnection
    );
    engine.load(mainUrl);

    const QString demoH264Path = parser.value(demoH264Opt);
    if (!demoH264Path.isEmpty()) {
        QTimer::singleShot(250, &app, [&backend, &app, demoH264Path]() {
            if (!backend.loadDemoH264(demoH264Path)) {
                qCritical("Failed to decode --demo-h264 fixture: %s", qPrintable(demoH264Path));
                app.exit(1);
            }
        });
    }

    const QString shotPath = parser.value(shotOpt);
    if (!shotPath.isEmpty()) {
        QTimer::singleShot(1400, &app, [&engine, &app, shotPath]() {
            const auto roots = engine.rootObjects();
            if (roots.isEmpty()) {
                qCritical("Failed to capture screenshot: no root QML object.");
                app.exit(1);
                return;
            }
            auto* win = qobject_cast<QQuickWindow*>(roots.first());
            if (!win) {
                qCritical("Failed to capture screenshot: root object is not a QQuickWindow.");
                app.exit(1);
                return;
            }
            const QImage img = win->grabWindow();
            if (img.isNull() || !img.save(shotPath, "PNG")) {
                qCritical("Failed to save screenshot PNG: %s", qPrintable(shotPath));
                app.exit(1);
                return;
            }
            app.quit();
        });
    }

    return app.exec();
}
