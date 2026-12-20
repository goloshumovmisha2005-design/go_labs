# go_labs — лабораторные работы по Go (СЯТП)

Голошумов Михаил Дмитриевич, группа КЕ-23-02.
Дисциплина: «Специализированные языки и технологии программирования».
Преподаватель: Греков Владимир Сергеевич.
Стенд: «Альт Рабочая станция» 11.x, ветка p11, x86-64, Go 1.26.x.

Код ЛР1 (standcheck) — отдельный репозиторий:
https://github.com/goloshumovmisha2005-design/go_lab1_sytp

`lab01/` в корне отсутствует: исходники стенда живут в go_lab1_sytp,
а материалы сдачи ЛР1 — в labs/lab01/.

## Навигация

| ЛР | Тема | Материалы | Код |
|----|------|-----------|-----|
| 1 | Воспроизводимое окружение Go | [labs/lab01](labs/lab01/) | [tag lab01](https://github.com/goloshumovmisha2005-design/go_lab1_sytp/tree/lab01) |
| 2 | Модули, интерфейсы, ошибки | [labs/lab02](labs/lab02/) | [tag lab02](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab02) |
| 3 | Потоковый CLI для JSONL | [labs/lab03](labs/lab03/) | [tag lab03](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab03) |
| 4 | Ограниченный конвейер | [labs/lab04](labs/lab04/) | [tag lab04](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab04) |
| 5 | Гонки и штатная остановка | [labs/lab05](labs/lab05/) | [tag lab05](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab05) |
| 6 | Безопасное чтение и atomic write | [labs/lab06](labs/lab06/) | [tag lab06](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab06) |
| 7 | Безопасный внешний процесс | [labs/lab07](labs/lab07/) | [tag lab07](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab07) |
| 8 | Защищённый HTTP API | [labs/lab08](labs/lab08/) | [tag lab08](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab08) |
| 9 | Аутентификация, роли, approval | [labs/lab09](labs/lab09/) | [tag lab09](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab09) |
| 10 | SQLite и долговременный аудит | [labs/lab10](labs/lab10/) | [tag lab10](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab10) |
| 11 | Security regression | [labs/lab11](labs/lab11/) | [tag lab11](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab11) |
| 12 | Fuzzing, профили, наблюдаемость | [labs/lab12](labs/lab12/) | [tag lab12](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab12) |
| 13 | Цепочка поставки и выпуск | [labs/lab13](labs/lab13/) | [tag lab13](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab13) |
| 14 | Провайдер-независимая модель | [labs/lab14](labs/lab14/) | [tag lab14](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab14) |
| 15 | Ограниченный агентный runtime | [labs/lab15](labs/lab15/) | [tag lab15](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab15) |
| 16 | MCP сервер и клиент | [labs/lab16](labs/lab16/) | [tag lab16](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab16) |
| 17 | Evaluation harness и gate | [labs/lab17](labs/lab17/) | [tag lab17](https://github.com/goloshumovmisha2005-design/go_labs/tree/lab17) |

## Проверка

    bash scripts/check.sh          # ЛР2–12
    bash scripts/gate.sh           # ЛР13+
    bash scripts/release.sh 0.13.0 # выпуск

Секреты (токены, API-ключ, рабочая БД) в репозиторий не входят.
PDF-отчёты собираются вне репозитория; исходники — в labs/labNN/report.md.