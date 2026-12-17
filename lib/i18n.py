"""GUI translations for LinOffice. Shell scripts stay in English."""

from __future__ import annotations

import re
import xml.etree.ElementTree as ET
from pathlib import Path

from PySide6.QtCore import QCoreApplication, QLibraryInfo, QLocale, QTranslator
from PySide6.QtWidgets import QMainWindow, QMessageBox, QVBoxLayout, QWidget

try:
    import paths as linoffice_paths
except ImportError:
    from lib import paths as linoffice_paths

GUI_LANG_AUTO = "auto"
GUI_LANG_ENGLISH = "en"


def tr(source: str, context: str = "LinOffice") -> str:
    return QCoreApplication.translate(context, source)


_STANDARD_BUTTON_LABELS = (
    (QMessageBox.StandardButton.Yes, "&Yes"),
    (QMessageBox.StandardButton.No, "&No"),
    (QMessageBox.StandardButton.Ok, "OK"),
    (QMessageBox.StandardButton.Cancel, "Cancel"),
    (QMessageBox.StandardButton.Save, "Save"),
    (QMessageBox.StandardButton.Discard, "Discard"),
)


def label_standard_buttons(box: QMessageBox) -> None:
    """Set Yes/No/OK/Cancel from the LinOffice catalog when qtbase translations are missing."""
    for button_id, source in _STANDARD_BUTTON_LABELS:
        button = box.button(button_id)
        if button is not None:
            button.setText(QCoreApplication.translate("QDialogButtonBox", source))


def question(parent, title, text, buttons, default=None):
    box = QMessageBox(parent)
    box.setIcon(QMessageBox.Icon.Question)
    box.setWindowTitle(title)
    box.setText(text)
    box.setStandardButtons(buttons)
    if default is not None:
        box.setDefaultButton(default)
    label_standard_buttons(box)
    return box.exec()


def i18n_dir() -> Path:
    return Path(linoffice_paths.I18N_DIR)


def _conf_gui_lang(conf_path: Path | None) -> str:
    if conf_path is None:
        conf_path = linoffice_paths.CONF_FILE
    try:
        content = Path(conf_path).read_text(encoding="utf-8")
    except OSError:
        return GUI_LANG_AUTO
    match = re.search(
        r'^[ \t]*GUI_LANG[ \t]*=[ \t]*(?:"([^"]*)"|\'([^\']*)\'|([^#\n]*?))\s*(?:#.*)?$',
        content,
        re.MULTILINE,
    )
    if not match:
        return GUI_LANG_AUTO
    value = next(group for group in match.groups() if group is not None).strip()
    return value or GUI_LANG_AUTO


def available_language_codes() -> list[str]:
    codes: set[str] = set()
    directory = i18n_dir()
    if directory.is_dir():
        for path in directory.glob("linoffice_*.qm"):
            code = path.stem.removeprefix("linoffice_")
            if code:
                codes.add(code)
        for path in directory.glob("linoffice_*.ts"):
            code = path.stem.removeprefix("linoffice_")
            if code:
                codes.add(code)
    return sorted(codes)


def _load_ts_mapping(path: Path) -> dict[tuple[str, str], str]:
    mapping: dict[tuple[str, str], str] = {}
    tree = ET.parse(path)
    for context in tree.findall("context"):
        name = context.findtext("name") or ""
        for message in context.findall("message"):
            source = message.findtext("source")
            translation = message.find("translation")
            if source is None or translation is None:
                continue
            if translation.get("type") == "unfinished":
                continue
            text = "".join(translation.itertext())
            if text:
                mapping[(name, source)] = text
    return mapping


class TsTranslator(QTranslator):
    """Loads a Qt .ts XML catalog when lrelease/.qm files are not present."""

    def __init__(self, mapping: dict[tuple[str, str], str], parent=None):
        super().__init__(parent)
        self._by_ctx = mapping
        self._by_src: dict[str, str] = {}
        for (_context, source), text in mapping.items():
            self._by_src.setdefault(source, text)

    def translate(self, context, sourceText, disambiguation=None, n=-1):  # noqa: N802
        if not sourceText:
            return ""
        text = self._by_ctx.get((context or "", sourceText))
        if not text:
            text = self._by_src.get(sourceText, "")
        return text

    def isEmpty(self):  # noqa: N802
        return not self._by_ctx


def language_display_name(code: str) -> str:
    if code == GUI_LANG_AUTO:
        return tr("System language")
    if code == GUI_LANG_ENGLISH:
        return tr("English")
    locale = QLocale(code)
    name = locale.nativeLanguageName()
    if not name:
        return code
    territory = locale.nativeTerritoryName()
    if "_" not in code.replace("-", "_") and territory:
        for suffix in (f" de {territory}", f" ({territory})"):
            if name.lower().endswith(suffix.lower()):
                name = name[: -len(suffix)].rstrip()
                break
    name = name[:1].upper() + name[1:]
    if "_" in code.replace("-", "_") and territory:
        territory = territory[:1].upper() + territory[1:]
        return f"{name} ({territory})"
    return name


def resolve_language(conf_path: Path | None = None) -> str:
    available = set(available_language_codes())
    configured = _conf_gui_lang(conf_path)
    if configured == GUI_LANG_ENGLISH:
        return GUI_LANG_ENGLISH
    candidates: list[str] = []
    if configured and configured != GUI_LANG_AUTO:
        candidates.append(configured)
        candidates.append(configured.replace("-", "_").split("_")[0])
    else:
        locale = QLocale.system()
        candidates.extend((locale.name(), locale.bcp47Name().replace("-", "_")))
        candidates.append(locale.name().split("_")[0])
        for ui in locale.uiLanguages():
            normalized = ui.replace("-", "_")
            candidates.append(normalized)
            candidates.append(normalized.split("_")[0])
    for candidate in candidates:
        if candidate in available:
            return candidate
    for candidate in candidates:
        normalized = candidate.replace("-", "_")
        short = normalized.split("_")[0]
        if short == "pt" and "pt_BR" in available:
            return "pt_BR"
        if normalized in ("zh_CN", "zh_Hans", "zh_SG") and "zh_CN" in available:
            return "zh_CN"
        if short == "zh" and normalized not in ("zh_TW", "zh_HK", "zh_Hant", "zh_MO") and "zh_CN" in available:
            return "zh_CN"
    return "en"


def install_translators(app, conf_path: Path | None = None) -> str:
    """Install LinOffice and Qt base translators. Returns the language code in use."""
    language = resolve_language(conf_path)
    translators: list[QTranslator] = []
    if language and language != "en":
        qm = i18n_dir() / f"linoffice_{language}.qm"
        ts = i18n_dir() / f"linoffice_{language}.ts"
        loaded = False
        if qm.is_file():
            app_translator = QTranslator(app)
            if app_translator.load(str(qm)):
                app.installTranslator(app_translator)
                translators.append(app_translator)
                loaded = True
        if not loaded and ts.is_file():
            mapping = _load_ts_mapping(ts)
            if mapping:
                app_translator = TsTranslator(mapping, app)
                app.installTranslator(app_translator)
                translators.append(app_translator)
        qt_path = QLibraryInfo.path(QLibraryInfo.LibraryPath.TranslationsPath)
        for prefix in ("qtbase", "qt"):
            qt_translator = QTranslator(app)
            if qt_translator.load(f"{prefix}_{language}", qt_path):
                app.installTranslator(qt_translator)
                translators.append(qt_translator)
                break
    app._linoffice_translators = translators
    app._linoffice_language = language
    return language


def finish_loaded_ui(host: QWidget, ui: QWidget) -> None:
    """Place a QUiLoader widget in host and size host to the translated hint."""
    design_w = max(ui.width(), ui.minimumWidth())
    design_h = max(ui.height(), ui.minimumHeight())
    if isinstance(host, QMainWindow):
        host.setCentralWidget(ui)
    else:
        layout = host.layout()
        if layout is None:
            layout = QVBoxLayout(host)
            layout.setContentsMargins(0, 0, 0, 0)
            layout.setSpacing(0)
        if layout.indexOf(ui) < 0:
            layout.addWidget(ui)
    hint = ui.sizeHint()
    min_hint = ui.minimumSizeHint()
    width = max(hint.width(), min_hint.width(), ui.minimumWidth(), design_w)
    height = max(hint.height(), min_hint.height(), ui.minimumHeight(), design_h)
    host.resize(width, height)
    if ui.minimumWidth() > 0:
        host.setMinimumWidth(ui.minimumWidth())
    if ui.minimumHeight() > 0:
        host.setMinimumHeight(ui.minimumHeight())
