cmake_minimum_required(VERSION 3.24)
project(amirror_kde VERSION 2.0.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_AUTOMOC ON)

# Enforce dynamic LGPL Qt 6 linking — never static Qt.
if(DEFINED QT_STATIC_BUILD AND QT_STATIC_BUILD)
    message(FATAL_ERROR "Static Qt builds are forbidden (LGPL-3 dynamic linking required).")
endif()

find_package(Qt6 6.8 REQUIRED COMPONENTS
    Core
    Gui
    Widgets
    Quick
    QuickControls2
    QuickDialogs2
    Test
)
find_package(KF6Kirigami REQUIRED)
find_package(KF6IconThemes REQUIRED)
find_package(KF6I18n REQUIRED)
find_package(KF6CoreAddons REQUIRED)
find_package(PkgConfig REQUIRED)
pkg_check_modules(PIPEWIRE IMPORTED_TARGET libpipewire-0.3)

get_filename_component(AMIRROR_REPO_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../.." ABSOLUTE)
if(NOT AMIRROR_CORE_LIB_DIR)
    set(AMIRROR_CORE_LIB_DIR "${AMIRROR_REPO_ROOT}/target/release")
endif()

find_library(AMIRROR_CORE_LIBRARY
    NAMES amirror_core
    HINTS "${AMIRROR_CORE_LIB_DIR}"
    REQUIRED
)

add_library(amirror_kde_core STATIC
    src/backend.cpp
    src/device_model.cpp
    src/pipewire_audio.cpp
    src/video_rhi_item.cpp
)

target_include_directories(amirror_kde_core PUBLIC
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
    "${CMAKE_CURRENT_SOURCE_DIR}/generated"
    "${AMIRROR_REPO_ROOT}/core/include"
    "${AMIRROR_REPO_ROOT}/core/amirror-ffi/include"
)

target_link_libraries(amirror_kde_core PUBLIC
    Qt6::Core
    Qt6::Gui
    Qt6::Widgets
    Qt6::Quick
    Qt6::QuickControls2
    Qt6::QuickDialogs2
    KF6::Kirigami
    KF6::IconThemes
    KF6::I18n
    KF6::CoreAddons
    "${AMIRROR_CORE_LIBRARY}"
)

if(PIPEWIRE_FOUND)
    target_compile_definitions(amirror_kde_core PUBLIC AMIRROR_HAVE_PIPEWIRE=1)
    target_link_libraries(amirror_kde_core PUBLIC PkgConfig::PIPEWIRE)
else()
    target_compile_definitions(amirror_kde_core PUBLIC AMIRROR_HAVE_PIPEWIRE=0)
endif()

# Include GuiPrivate only if available for QRhi headers on Qt 6.x.
find_package(Qt6 QUIET COMPONENTS GuiPrivate)
if(TARGET Qt6::GuiPrivate)
    target_link_libraries(amirror_kde_core PUBLIC Qt6::GuiPrivate)
endif()

add_executable(amirror-qt
    src/main.cpp
)

target_link_libraries(amirror-qt PRIVATE amirror_kde_core)

set_target_properties(amirror-qt PROPERTIES
    INSTALL_RPATH "$ORIGIN:$ORIGIN/../lib:${AMIRROR_CORE_LIB_DIR}"
    BUILD_RPATH "${AMIRROR_CORE_LIB_DIR}"
)

qt_add_qml_module(amirror-qt
    URI app.amirror.ui
    VERSION 1.0
    RESOURCE_PREFIX /
    QML_FILES
        qml/Main.qml
        qml/DevicesPage.qml
        qml/SettingsPage.qml
)

qt_add_resources(amirror-qt "spina_tokens_qrc"
    PREFIX "/app/amirror/tokens"
    BASE "${CMAKE_CURRENT_SOURCE_DIR}/generated"
    FILES
        generated/SpinaTokens.generated.qml
        generated/qmldir
)

install(TARGETS amirror-qt RUNTIME DESTINATION bin)
install(FILES data/app.amirror.desktop DESTINATION share/applications)
install(FILES "${CMAKE_CURRENT_SOURCE_DIR}/../gnome/data/app.amirror.svg" DESTINATION share/icons/hicolor/scalable/apps)

enable_testing()

add_executable(tst_amirror_kde tests/tst_amirror_kde.cpp)
target_link_libraries(tst_amirror_kde PRIVATE amirror_kde_core Qt6::Test)
set_target_properties(tst_amirror_kde PROPERTIES
    BUILD_RPATH "${AMIRROR_CORE_LIB_DIR}"
)
add_test(NAME tst_amirror_kde COMMAND tst_amirror_kde)
set_tests_properties(tst_amirror_kde PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=offscreen")
