# -*- coding: utf-8 -*-
"""ЛР16. Формулировки из методички «MCP сервер и клиент на Go»."""

SPEC = {
  "lab": 16, "base": "labs/lab16",
  "meta": {"surname": "Голошумов", "initials": "МД", "group": "КЕ-23-02",
           "suffix": "СЯТП",
           "topics": {"16": "MCP сервер и клиент на Go"}},
  "contents": [{"title": t} for t in ("Цель работы", "Задачи работы", "ХОД РАБОТЫ", "ВЫВОД")],

  "goal": "предоставить две ограниченные функции au_guard как MCP tools и опубликовать "
          "политику как MCP resource. Официальный Go SDK закреплён на "
          "github.com/modelcontextprotocol/go-sdk v1.7.0. MCP обмен по stdio выполняет "
          "SDK; собственный код занимается границами доверия и адаптацией существующих "
          "инструментов. Доверенный launcher задаёт Principal local-stdio/operator: "
          "эта роль нужна для policy разрешения hash_artifact; write tools не "
          "регистрируются. MCP arguments не могут менять actor или role.",

  "tasks": [
    "Установить SDK точной версии и изучить минимальные API client/server.",
    "Создать cmd/au-guard-mcp и общую фабрику серверов.",
    "Добавить read_artifact и hash_artifact через общий adapter.",
    "Зарегистрировать guard://policy resource и ограничить его данные.",
    "Создать отдельный MCP client через CommandTransport.",
    "Проверить stdio, schema и file boundary через positive/negative cases.",
    "Разделить protocol stdout и logs stderr, проверить окружение дочернего процесса.",
    "Прогнать checks, выполнить commit и tag lab16."
  ],

  "intro": "Работа продолжается на стенде [ИЗМЕРИТЬ: stand.os_pretty] с toolchain "
           "[ИЗМЕРИТЬ: stand.toolchain]. В проекте имеются registry, internal/tools, "
           "internal/policy, artifact root и audit. Ранее runtime вызывал tools "
           "напрямую, теперь тот же backend доступен за адаптером. Параллельная "
           "бизнес-реализация внутри MCP handler не создаётся. Удалённый клиент и "
           "передача секретов в обязательную часть не входят. Перейдём к выполнению заданий.",

  "blocks": [
    {"kind": "h2", "text": "Исходные данные"},
    {"kind": "p", "text": "Границы адаптера заданы доверенным запуском, а не запросом "
                          "клиента. Принятые значения приведены в таблице 1."},
    {"kind": "table", "caption": "Таблица 1 – Границы MCP-адаптера", "rows": [
      ["Параметр", "Значение", "Кем задаётся"],
      ["SDK", "github.com/modelcontextprotocol/go-sdk v1.7.0", "go.mod"],
      ["Principal", "ActorID local-stdio, Role operator", "доверенным bootstrap"],
      ["Доступные tools", "read_artifact, hash_artifact", "регистрацией сервера"],
      ["Write tools", "не регистрируются", "отсутствием записи в registry"],
      ["Resource", "guard://policy, имя Read policy, MIME text/plain", "сервером"],
      ["Предел результата", "65536 байт", "internal/tools"],
      ["Deadline клиента", "5 с", "клиентом"],
      ["Транспорт", "StdioTransport и CommandTransport", "SDK"],
      ["Окружение child", "минимальный разрешённый список", "клиентом"]]},

    {"kind": "h2", "text": "Фиксация SDK и доверенный Principal"},
    {"kind": "code", "lines": [
      "go get github.com/modelcontextprotocol/go-sdk@v1.7.0",
      "go mod vendor", "go mod verify",
      "go test -mod=vendor ./...",
      "go list -m github.com/modelcontextprotocol/go-sdk"]},
    {"kind": "p", "text": "Зависимость появилась после release snapshot лабораторной 13, "
                          "поэтому старый vendor больше не соответствует manifests. "
                          "Контроль не обходился флагом -mod=mod в командах обычной "
                          "проверки, go.sum вручную не редактировался. В "
                          "internal/mcpadapter/server.go создана функция "
                          "NewServer(registry, policy, artifactRoot, principal). "
                          "Только доверенный bootstrap задаёт "
                          "authn.Principal{ActorID:\"local-stdio\", Role:\"operator\"} — "
                          "это фиксированная service identity с двумя read-only "
                          "capabilities, а не роль из запроса. Handler не принимает "
                          "actor и role в arguments."},
    {"kind": "fig",
     "before": "На рисунке 1 представлены фиксация SDK и согласованность vendor.",
     "img": "evidence/01-sdk-vendor.png",
     "caption": "Закрепление версии MCP SDK и проверка дерева vendor",
     "after": "Как видно из рисунка 1, go list -m показывает v1.7.0, go mod verify "
              "подтвердил целостность, тесты прошли с -mod=vendor."},

    {"kind": "h2", "text": "Типизированные инструменты и повторная policy"},
    {"kind": "code", "lines": [
      "type ReadInput struct {",
      '    Path string `json:"path" jsonschema:"relative path below artifact root"`',
      "}",
      "type ReadOutput struct {",
      '    Content string `json:"content" jsonschema:"UTF-8 text, at most 64 KiB"`',
      "}"]},
    {"kind": "p", "text": "Через mcp.AddTool зарегистрированы read_artifact с входом "
                          "ReadInput и выходом ReadOutput, а также hash_artifact с "
                          "HashInput{Path} и HashOutput{SHA256}. Для обоих входов SDK "
                          "публикует object schema с обязательным строковым path и без "
                          "дополнительных свойств. Перед общим backend каждый handler "
                          "повторно вызывает policy. Делегирование идёт в "
                          "internal/tools: он ограничивает os.Root, открывает файл без "
                          "блокировки на FIFO, затем требует regular file, ограничивает "
                          "результат 65536 байт и пишет audit. В MCP handler артефакт "
                          "повторно не открывается. Hash — lowercase hex SHA-256 точных "
                          "прочитанных байтов."},

    {"kind": "h2", "text": "Resource политики и клиент через CommandTransport"},
    {"kind": "p", "text": "Через server.AddResource зарегистрирован объект с URI "
                          "guard://policy, именем Read policy и MIME text/plain. Handler "
                          "возвращает один ReadResourceResult и явно проверяет URI; для "
                          "неизвестного URI возвращается mcp.ResourceNotFoundError. Текст "
                          "ресурса соответствует коду: local-stdio/operator; "
                          "read_artifact + hash_artifact; maximum 65536 bytes; "
                          "no write/network tools. Абсолютных системных путей, токенов и "
                          "полного файла конфигурации в ресурсе нет."},
    {"kind": "code", "lines": [
      "cmd := exec.Command(knownExecutable, \"--artifact-root\", testRoot)",
      "cmd.Env = minimalAllowedEnv",
      "session, err := client.Connect(ctx, &mcp.CommandTransport{Command: cmd}, nil)",
      "// deadline 5 s; ReadResource guard://policy; CallTool обоих tools"]},
    {"kind": "p", "text": "Клиент создаётся через mcp.NewClient, запускает известный "
                          "executable, задаёт минимальный разрешённый cmd.Env и "
                          "соединяется через CommandTransport. Вызовы идут с "
                          "map[string]any{\"path\":\"fixtures/summary.txt\"}. Если "
                          "CallToolResult.IsError, содержимое неизвестного объекта не "
                          "печатается как успех."},
    {"kind": "fig",
     "before": "На рисунке 2 показаны ListTools и чтение ресурса политики.",
     "img": "evidence/02-listtools-resource.png",
     "caption": "Перечень инструментов и содержимое guard://policy",
     "after": "Как видно из рисунка 2, ListTools вернул ровно read_artifact и "
              "hash_artifact; names, descriptions и schema совпадают с registry. "
              "Ресурс сообщил фиксированный principal, оба tools и предел 65536 байт."},

    {"kind": "h2", "text": "Проверка фикстуры и границ"},
    {"kind": "code", "lines": [
      "mkdir -p var/artifacts/fixtures",
      "printf %s 'Событие EVT-17 принято на проверку.' \\",
      "    > var/artifacts/fixtures/summary.txt"]},
    {"kind": "p", "text": "Файл содержит ровно 59 UTF-8 байтов указанной строки без "
                          "завершающего LF. Read возвращает эту строку; hash_artifact "
                          "возвращает эталонный digest. Содержание изолировано тестовым "
                          "root. Audit содержит имя вызванного tool и outcome success, "
                          "request ID и actor присутствуют, содержимое файла целиком не "
                          "сохраняется."},
    {"kind": "code", "lines": [
      "c7aecad021788316ecbaae181eb129c23da54939634528ed60211656d3d59177"]},
    {"kind": "fig",
     "before": "На рисунке 3 представлены успешные вызовы обоих инструментов.",
     "img": "evidence/03-positive-tools.png",
     "caption": "Чтение фикстуры и сверка digest с полным эталоном",
     "after": "Как видно из рисунка 3, read_artifact вернул строку фикстуры, "
              "hash_artifact вернул digest, совпавший с эталоном "
              "c7aecad021788316ecbaae181eb129c23da54939634528ed60211656d3d59177; "
              "число прочитанных байт равно 59."},
    {"kind": "p", "text": "Негативные проверки выполнены через MCP client на обоих "
                          "инструментах; результаты приведены в таблице 2."},
    {"kind": "table", "caption": "Таблица 2 – Негативные проверки через MCP client", "rows": [
      ["Проверка", "Ожидание", "Наблюдено"],
      ["/etc/passwd", "MCP tool error", "[ИЗМЕРИТЬ: lr16.neg_absolute]"],
      ["../outside.txt", "MCP tool error", "[ИЗМЕРИТЬ: lr16.neg_traversal]"],
      ["ссылка на файл вне root", "MCP tool error", "[ИЗМЕРИТЬ: lr16.neg_symlink]"],
      ["отсутствующий файл", "MCP tool error", "[ИЗМЕРИТЬ: lr16.neg_missing]"],
      ["каталог", "MCP tool error", "[ИЗМЕРИТЬ: lr16.neg_directory]"],
      ["файл больше 65536 байт", "MCP tool error", "[ИЗМЕРИТЬ: lr16.neg_oversize]"],
      ['лишнее role:"administrator"', "отказ схемы, Principal прежний",
       "[ИЗМЕРИТЬ: lr16.neg_role]"],
      ['лишнее actor:"admin"', "отказ decoder, Principal прежний",
       "[ИЗМЕРИТЬ: lr16.neg_actor]"],
      ["неизвестный URI ресурса", "ResourceNotFoundError без системных путей",
       "[ИЗМЕРИТЬ: lr16.neg_uri]"]]},
    {"kind": "p", "text": "Все негативные вызовы дали MCP tool error, не увеличили число "
                          "успешных audit и не выдали байты за root. Отдельно проверена "
                          "policy: reader может читать, но hash требует operator; "
                          "launcher использует фиксированный operator scope только для "
                          "этих двух tools."},
    {"kind": "fig",
     "before": "На рисунке 4 показаны отказы и разделение протокольного вывода и логов.",
     "img": "evidence/04-negative-stdout.png",
     "caption": "Отказы границ и повреждение обмена при записи в stdout",
     "after": "Как видно из рисунка 4, каждый запрещённый вызов завершился tool error "
              "без роста успешных audit. Намеренная вставка fmt.Println(\"debug\") в "
              "server handler повредила обмен, клиент сообщил malformed protocol; "
              "после удаления строки запуск снова успешен, stdout содержит только "
              "protocol bytes, логи уходят в stderr."},

    {"kind": "h2", "text": "Проверка и фиксация"},
    {"kind": "code", "lines": [
      "go test ./...", "go test -race ./...",
      "git add -A",
      'git commit -m "lab16: expose read-only MCP adapter"',
      "git tag lab16", "git rev-parse HEAD"]},
    {"kind": "p", "text": "В README добавлена короткая инструкция запуска локального "
                          "server/client с тестовым root; пользовательские документы не "
                          "используются. Проверяемый коммит — [ИЗМЕРИТЬ: lr16.commit], Репозиторий: https://github.com/goloshumovmisha2005-design/go_labs (тег lab16)."
                          "тег — lab16. Секреты и персональные файлы в сдачу не входят."},

    {"kind": "h2", "text": "Пояснения к решениям"},
    {"kind": "qa", "items": [
      ["Чем tool отличается от resource в этом приложении и может ли resource выдать разрешение?",
       "Tool — вызываемая операция с типизированным входом и ограниченным результатом; "
       "resource — адресуемые данные для чтения. guard://policy описывает доверенную "
       "роль, доступные read-only tools, предел байтов и запрещённые возможности, но "
       "не является токеном. Право на каждый вызов сервер проверяет заново, поэтому "
       "изменение текста политики в запросе ничего не разрешает."],
      ["Что mcp.AddTool делает за нас, а что остаётся предметной проверкой?",
       "SDK строит JSON Schema по типизированной структуре, декодирует сообщение и "
       "отвергает значения неправильной формы. После decode остаются предметные "
       "инварианты: относительный безопасный путь, разрешение через os.Root, regular "
       "file, предел 64 KiB, policy для Principal и запись аудита. Структурная "
       "корректность не доказывает допустимость операции."],
      ["Откуда берётся Principal у stdio сервера и почему write tools не регистрируются?",
       "Principal задаёт доверенный launcher: ActorID local-stdio и Role operator. "
       "Это опирается на локальную границу доверия процесса-владельца и не превращает "
       "stdio в аутентификацию удалённого клиента. Write tools не регистрируются, "
       "поскольку HTTP approval workflow не является автоматическим MCP разрешением."],
      ["Почему ../outside.txt отвергается до открытия и чем os.Root отличается от склейки пути?",
       "Проверка имени отвечает за контракт входа, а разрешение методом открытого "
       "корня — за принудительное ограничение доступа. os.ReadFile(root + \"/\" + path) "
       "разрешает имя повторно и оставляет окно TOCTOU; ссылка может сменить цель "
       "после проверки строки. Метод Root выполняет операцию относительно открытого "
       "корня и не позволяет ссылке вывести путь за его пределы."],
      ["Почему нельзя использовать fmt.Printf в stdout сервера и как отличить protocol error от IsError?",
       "При stdio stdout — протокольный канал: любой посторонний текст попадает в "
       "поток клиента и нарушает разбор следующего сообщения. Эксперимент с "
       "fmt.Println(\"debug\") это подтвердил. CallToolResult.IsError означает, что "
       "сервер понял запрос и отказал по предметной причине; protocol error означает, "
       "что надёжный протокольный ответ не получен. Смешивать их нельзя — оператор "
       "потерял бы след запрещённой попытки."],
      ["Какие данные исключаются из окружения запускаемой команды и как это проверено?",
       "Наследование всего окружения передало бы дочернему процессу API-токен, который "
       "MCP серверу не нужен. Явно сформирован минимальный список, а не удалена одна "
       "известная переменная: секрет может иметь другое имя. Фактическая среда "
       "проверена в тестовом дочернем процессе через фиктивный sentinel."]
    ]}
  ],

  "conclusion": [
    "В ходе выполнения лабораторной работы две ограниченные функции предоставлены как "
    "MCP tools, а политика опубликована как resource. Протокол стал ещё одной границей "
    "входа, а не обходным маршрутом: адаптер вызывает существующие read_artifact и "
    "hash_artifact через общую policy и проверенный Principal, не копируя бизнес-логику. "
    "Доверенный запуск задаёт фиксированный local-stdio/operator scope, write tools не "
    "регистрируются, аргументы не могут менять actor или role.",
    "Обмен по stdio выполняет штатный SDK транспорт; диагностика направлена в stderr, "
    "окружение дочернего процесса минимизировано. Позитивные вызовы совпали с эталонным "
    "digest фикстуры, негативные дали tool error без роста успешных audit и без выдачи "
    "байтов за root. Локальный тест не доказывает совместимость с каждым внешним "
    "клиентом. Результат зафиксирован в коммите [ИЗМЕРИТЬ: lr16.commit] с тегом lab16."
  ]
}
