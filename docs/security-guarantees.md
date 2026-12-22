# Карта «гарантия → тест → наблюдаемый эффект» (ЛР11)

| Гарантия | Тест | Наблюдаемый эффект |
|---|---|---|
| Невалидный JSON не достигает прикладной логики | `httpapi.TestRejectsSecondJSONValue` | `fakeIngestor.calls == 0`, таблицы не изменились |
| Второй JSON-объект отвергается | `httpapi.TestRejectsSecondJSONValue/two_objects` | 400, ноль вызовов |
| Тело свыше 1 MiB отвергается до обработки | `httpapi.TestOversizedBodyReturns413WithoutEffect` | 413, ноль вызовов, ноль строк |
| Роль нельзя повысить полем body | `httpapi.TestBodyCannotEscalateRole`, `authn.TestPrincipalComesFromTokenRecord` | 400; `Principal` равен записи токена |
| Отсутствующий principal — fail closed | `authn.TestMissingPrincipalFailsClosed` | 401, downstream не вызван |
| reader не получает write-право | `httpapi.TestReaderCannotIngestOrHash` | 403, ноль строк, две audit-записи `deny` |
| Матрица роль × tool, отказ по умолчанию | `policy.TestRoleToolMatrix` | неизвестные роль и tool дают deny |
| Approval привязан к actor/tool/target/hash | `store.TestApprovalBindingNegatives` | отказ, статус не `consumed`, эффектов 0 |
| Ключ идемпотентности не равен target approval | `store.TestIdempotencyKeyIsNotApprovalTarget` | действие проходит, audit target = event_id |
| Срок approval сравнивается по времени | `store.TestApprovalExpiryUsesTimeNotStringOrder` | «ровная» секунда не даёт ложного expired |
| Подтверждает другой administrator | `httpapi.TestConfirmRequiresDifferentAdministrator` | operator/reader 403, повтор 409, эффект не создан |
| Чужой actor не использует approval | `httpapi.TestOtherActorCannotUseApproval` | 403, `review_actions` пуст |
| Изменённые аргументы не проходят | `httpapi.TestApprovalCannotChangeArguments` | 403, эффект 0; точные аргументы дают 1 |
| Сбой в середине записи откатывает событие и решение | `store.TestEventAndAuditRollbackTogether` | `COUNT(*)=0` для events/decisions/audit |
| Внешний ключ включён | `store.TestForeignKeyRejectsDecisionWithoutEvent` | решение без события отклонено |
| SQL-подобный текст остаётся данными | `store.TestSQLPayloadStaysData` | таблица audit существует, решение observe |
| Отказ apply откатывает эффект и ключ | `store.TestIdempotencyRejectsChangedPayload` | `side_effects=0`, ключей 0 |
| Тот же ключ с другим hash — конфликт | `store.TestIdempotencyRejectsChangedPayload` | `ErrIdempotencyConflict` |
| Точный повтор возвращает прежние байты | `store.TestIdempotencySurvivesReopen` | `Replayed=true`, apply не вызван |
| Конкурентный повтор — один эффект | `store.TestConcurrentIdempotencySingleEffect`, `store.TestConcurrentApprovalSingleEffect` | apply вызван один раз |
| Approval переживает перезапуск | `store.TestApprovalSurvivesReopen` | статус `confirmed` после reopen |
| Audit отказа без секретов | `httpapi.TestAuditHasNoSecrets` | нет message и Authorization |
| Request ID генерирует сервер | `httpapi.TestRequestIDIsServerGenerated` | 32 hex, не равен клиентскому |

## Границы свидетельств

- `-race` обнаруживает гонки только на исполненных путях данного запуска.
- Coverage показывает посещённые строки, а не корректность ожиданий.
- Все SQLite-тесты используют `t.TempDir`; `var/state.db` не задействован.
