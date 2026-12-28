# TVMirror: заметки для агентов

- Локальные отчёты (JSON + текст): `~/Library/Application Support/TVMirror/reports`. Сначала прочитайте свежий отчёт; отдельный лог Menu — `~/Library/Logs/TVMirrorMenu.log`. Не публикуйте их без разрешения владельца.
- Без Xcode: `./build-headless.sh --menubar TVMirror/build/verify/TVMirrorMenu.app` для AppKit, `./build-headless.sh TVMirror/build/verify/TVMirrorHeadless.app` для CLI. Проверяйте через `--help` и офлайн-тесты в `TVMirror/Tests/`, не запуском приложения.
- Не заменяйте рабочую `.app`, не останавливайте текущий TVMirror, не меняйте TCC и не запускайте поиск, захват или DLNA на реальном ТВ без разрешения владельца.
- Если значок скрыт за вырезом, откройте TVMirror Menu из «Программ» — появится окно управления. Закрытие окна не завершает приложение; запуск при входе тихий, кроме предупреждений.
- «Интерактив» по умолчанию: 1080p60, padding 8000, догон `target 1.0`, `rate 0.85`. «Кино»: 1080p60, padding 8000, без догона (`target 1.5` — диагностический). `Расширить` — виртуальный экран, `Дублировать` — основной.
