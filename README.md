# 📦 GravitySDK for iOS

`GravitySDK` — это мощный инструмент для интеграции персонализированного контента, отслеживания взаимодействия пользователей и отображения кампаний в мобильных iOS-приложениях. Он позволяет получать контент по шаблонам, отслеживать события и отображать контент в различных форматах (модальное окно, полноэкранный режим, bottom sheet).

## 📚 Оглавление

- [✨ Возможности](#возможности)
- [🚀 Установка](#установка)
- [⚙️ Инициализация](#инициализация)
- [🔧 Дополнительные параметры initialize](#дополнительные-параметры-initialize)
- [🎨 ProductViewBuilder — кастомизация отображения продуктов](#productviewbuilder--кастомизация-отображения-продуктов)
- [🧑 Пользователь и настройки](#пользователь-и-настройки)
- [📄 Отслеживание и события](#отслеживание-и-события)
- [📈 Взаимодействие](#взаимодействие)
- [🧩 Получение контента](#получение-контента)
- [🖼️ Отображение контента](#отображение-контента)
- [🧱 Inline-контент](#inline-контент)
- [❗ Обработка ошибок](#обработка-ошибок)

## Возможности

- Инициализация SDK с ключом API и параметрами секции
- Настройка контента и прокси
- Отслеживание посещений страниц и пользовательских событий
- Получение контента по шаблону
- Отображение контента в:
    - Модальном окне
    - Bottom sheet
    - Полноэкранном режиме
    - Snackbar
    - Bottom sheet с рядом товаров
- Отправка взаимодействий с контентом и продуктами

## Установка

Добавь зависимость через Swift Package Manager:

```
https://github.com/Gravity-Field/gravity-sdk-ios.git
```

Или в `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/Gravity-Field/gravity-sdk-ios.git", from: "1.6.1")
]
```

## Инициализация

Для работы SDK необходимо провести базовую инициализацию, передав параметры `apiKey` и `section`. Их можно найти в личном кабинете.

```swift
GravitySDK.initialize(
    apiKey: "your-api-key",
    section: "your-section-id"
)
```

## Настройка демоприложения

Для `Example/GravitySDKDemo` задайте `GRAVITY_DEMO_API_KEY` и `GRAVITY_DEMO_SECTION`
в переменных окружения локальной схемы Xcode (Edit Scheme → Run → Arguments →
Environment Variables). Без этих значений приложение покажет инструкцию настройки
и не будет отправлять запросы в SDK. Не сохраняйте ключ в общей `.xcscheme` в Git.

Используйте отдельный демонстрационный проект и ключ с минимально необходимыми
правами. Ключ, доступный мобильному клиенту, можно извлечь на устройстве;
локальная настройка защищает репозиторий, но не делает ключ серверным секретом.
Если ключ уже был закоммичен, замените его: переписывание истории не удаляет
чужие клоны и сохранённые версии diff в GitLab.

## Дополнительные параметры initialize

```swift
GravitySDK.initialize(
    apiKey: String,
    section: String,
    gravityEventCallback: GravityEventCallback? = nil,
    gravityContentCallback: GravityContentCallback? = nil,
    productViewBuilder: ProductViewBuilder? = nil,
    productFilter: ProductFilter? = nil,
    uiSettings: UISettings? = nil,
    logLevel: LogLevel = .error,
    inAppPreparation: InAppPreparation? = nil
)
```

- `productViewBuilder` — кастомная отрисовка карточек продуктов
- `gravityEventCallback` — колбэк, вызываемый при трекинге событий
- `gravityContentCallback` — колбэк с контентом кампании для приложений, которые рисуют его сами. Вызывается в главном потоке с тем же ответом, что возвращают `trackViewNoShow`, `triggerEventNoShow`, `getContentBySelectorWithDetails` и `getContentByCampaignIdWithDetails`
- `productFilter` — фильтр продуктов
- `uiSettings` — шрифт текстов SDK, например `UISettings(fontName: "Inter-Regular")`
- `logLevel` — уровень логирования SDK. По умолчанию `.error` — видны только ошибки
- `inAppPreparation` — [подготовка in-app перед показом](#подготовка-in-app-перед-показом)

## ProductViewBuilder — кастомизация отображения продуктов

ProductViewBuilder — это интерфейс, предназначенный для кастомной отрисовки карточек продуктов в рамках кампаний. Он предоставляет гибкость, позволяя разработчику контролировать внешний вид товаров, интегрированных в кампанию, чтобы они соответствовали стилю приложения.

**Зачем это нужно?**

Часть кампаний содержит продукты (например, рекомендованные товары, акции, предложения). Чтобы эти карточки визуально вписывались в интерфейс приложения, необходимо передать в SDK свою реализацию ProductViewBuilder.

Если не указать productViewBuilder, продукты не будут отображены.

## Пользователь и настройки

```swift
GravitySDK.instance.setUser(userId: "user-id", sessionId: "session-id")
// После setUser() все последующие запросы SDK, включая запросы контента
// (getContent*, GravityInlineView, автопоказ in-app), уходят от имени этого пользователя.

GravitySDK.instance.setOptions(
    options: Options(...),
    contentSettings: ContentSettings(...),
    proxyUrl: url
)
```

## Отслеживание и события

```swift
GravitySDK.instance.trackView(
    pageContext: PageContext(...),
    viewController: viewController
)

GravitySDK.instance.triggerEvent(
    events: [TriggerEvent(...)],
    pageContext: PageContext(...),
    viewController: viewController
)
```

У всех событий есть два необязательных поля:

- `customProps` — дополнительные свойства `[String: String]` (только строковые значения: числа передавайте строкой, вложенные объекты и списки сервер не принимает);
- `eventTime` — когда событие произошло (`Date`). SDK отправляет его в UTC; если не задано, подставляется время вызова `triggerEvent`.

```swift
AddToCartEvent(
    value: 99.99,
    productId: "sku-123",
    quantity: 1,
    customProps: ["list": "search"],
    eventTime: Date()
)
```

У `CustomEvent` дополнительно есть `cuid` / `cuidType` (идентификатор пользователя, как у `LoginEvent`) и `cart` (список `CartItem`).

## Взаимодействие

```swift
GravitySDK.instance.sendContentEngagement(engagement: ContentImpressionEngagement(...))
GravitySDK.instance.sendContentEngagement(engagement: ContentClickEngagement(content: content, campaign: campaign))
GravitySDK.instance.sendProductEngagement(engagement: ProductClickEngagement(...))
```

`ContentClickEngagement` — клик по контенту, который приложение отрисовало само. Не отправляйте его для контента, который рисует SDK: такие клики SDK учитывает сам, и клик посчитается дважды.

## Получение контента

```swift
let response = await GravitySDK.instance.getContentBySelector(
    selector: "selector",
    pageContext: PageContext(...)
)

// модель + сырой JSON того же ответа — для собственной отрисовки
let details: GravityDataResponse<ContentResponse>? = await GravitySDK.instance.getContentBySelectorWithDetails(
    selector: "selector",
    pageContext: PageContext(...)
)
// также getContentByCampaignIdWithDetails(campaignId, pageContext)
```

`details.json` — весь ответ сервера как `JSONValue` (`.string`, `.integer`, `.number`, `.bool`, `.null`, `.array`, `.object`), включая ключи, которых нет в модели. Методы ничего не показывают: `contentLoaded` уходит как раньше, а impression / visible impression приложение отправляет само через `sendContentEngagement`, когда действительно показало контент.

### Произвольные ключи `variables`

Кроме типизированных полей (`elements`, `frameUI`, …) объект `variables` кампании может содержать любые ключи, заданные в дашборде Gravity. Они доступны без разбора сырого JSON:

- `content.rawVariables` — весь объект `variables` как `[String: JSONValue]` (пустой, если `variables` нет);
- `content.variables?["<ключ>"]` — значение по ключу (`JSONValue?`: `nil`, если ключа нет, `.null`, если в нём записан `null`);
- у `JSONValue` есть `stringValue`, `intValue`, `int64Value`, `doubleValue`, `boolValue`, `arrayValue`, `objectValue`, `isNull` и доступ по ключу / индексу для вложенных значений.

```swift
let campaign = details.data.data[0]
let content = campaign.payload[0].contents[0]

// A/B-параметр, заданный в кампании
let color = content.rawVariables["ab_button_color"]?.stringValue
// ...применили к своему UI, показали — сообщаем о показе
GravitySDK.instance.sendContentEngagement(
    engagement: ContentImpressionEngagement(content: content, campaign: campaign)
)
```

`rawVariables` — **полный** объект `variables`, включая типизированные ключи; типизированные поля и встроенный рендеринг работают как раньше. Набор ключей определяется настройками кампании, SDK их не валидирует.

## Отображение контента

Отображение контента происходит автоматически после вызова одного из методов: `trackView`
или `triggerEvent`

## Inline-контент

`GravityInlineView` (UIKit) и `GravityInlineSwiftUIView` (SwiftUI) показывают контент кампании прямо на экране приложения:

```swift
// UIKit
let inlineView = GravityInlineView(selector: "homepage-banner")
inlineView.placeholderId = "top"            // какой плейсхолдер кампании показать
inlineView.contentHeight = 140              // своя высота вместо высоты из кампании
inlineView.onLoaded = { /* контент загружен */ }
inlineView.initialize(pageContext: pageContext)

// SwiftUI
var inline = GravityInlineSwiftUIView(
    selector: "homepage-banner",
    pageContext: pageContext,
    placeholderId: "top"
)
inline.contentHeight = 140
inline.onLoaded = { /* контент загружен */ }
```

- `placeholderId`, `contentHeight` и `onLoaded` необязательны.
- Своя высота занята и во время загрузки. Если контента нет, блок сворачивается.
- При смене пользователя блок загружает контент заново.

## Обработка ошибок

Настройки `setOptions`, `offlineQueueSettings`, `errorReportingEnabled`, `isFetchContentOnTrack`
и `staleContentTimeout` можно задавать до
`GravitySDK.initialize(...)`: они применяются и сохраняются при повторной инициализации.
Методы UID `getUserId`, `setUserIdListener`, `resetUser` и `restoreUserId` также работают до инициализации.
Если нужно изменить настройки до первой отправки старых записей очереди, вызовите `setOptions()` перед `initialize()`.
Остальные методы, требующие инициализации, до неё безопасно игнорируются:
в лог пишется сообщение об ошибке, а методы, возвращающие значение, возвращают `nil`.

Проверить состояние инициализации можно так:

```swift
if GravitySDK.isInitialized {
    // SDK готов к работе
}
```

## Подготовка in-app перед показом

`initialize` принимает необязательный `inAppPreparation`. Обработчик получает контент и кампанию, асинхронно проверяет товары и возвращает контент для показа либо `nil`, чтобы пропустить этот in-app и перейти к следующей кампании.

```swift
GravitySDK.initialize(
    apiKey: "your-api-key",
    section: "your-section-id",
    productViewBuilder: reviewIntegration.productViewBuilder,
    inAppPreparation: reviewIntegration.preparation()
)
```

[Пример ReviewPromptIntegration](Example/GravitySDKDemo/GravitySDKDemo/ReviewPromptIntegration.swift) включает интерфейс клиентского API eligibility, карточку с кнопкой «Оставить отзыв» и обновление локального статуса через `didSubmitReview(sku:)` после успешной отправки отзыва. Карточка вызывает `dismissInApp`; SDK закрывает sheet и затем вызывает `onOpenReview` для маршрутизации приложения. В demo-приложении пример подключён через [ReviewPromptCoordinator](Example/GravitySDKDemo/GravitySDKDemo/ReviewPromptCoordinator.swift): `DemoReviewEligibilityAPI` проверяет локальный `ReviewStatusStore`, который сохраняется между запусками. Это демонстрация клиентской фильтрации, а не серверное API отзывов. В приложении клиента замените эту проверку обращением к своему API и обновляйте локальный статус только после успешной отправки отзыва.

Обработчик можно написать напрямую:

В примере задайте `selector` кампании отзывов и `fallbackProductViewBuilder` для остальных кампаний. Если у кампании нет selector, ограничьте обработку по `campaign.payload.first?.campaignId`.

```swift
let preparation = InAppPreparation(timeout: 5) { content, campaign in
    guard campaign.selector == "purchase-reviews" else { return content }
    let skus = content.products?.slots?.compactMap { $0.item["sku"] as? String } ?? []
    guard !skus.isEmpty else { return nil }
    let eligible = try await reviewAPI.eligibleSkus(Array(Set(skus)))
    return content.filteringProducts { slot in
        guard let sku = slot.item["sku"] as? String else { return false }
        return eligible.contains(sku)
    }
}
```

Порядок: `/choose` → существующий синхронный `productFilter` → content-loaded tracking → задержка кампании → `inAppPreparation` → повторная проверка возможности показа → UI и impression-события. Обработчик применяется к автоматическому показу после `trackView`/`triggerEvent`, а также при `open_step`. Получение через `getContentBy*` и inline-виджеты сохраняют прежнее поведение.

- Без обработчика нет ожидания API. Для других кампаний верните исходный `content`.
- `filteringProducts` сохраняет исходные слоты, порядок, tracking-данные и метаданные; пустой результат возвращает `nil`. Кампанию, в которой показывать нечего (например, только пустой блок товаров), SDK пропускает и без обработчика.
- Таймаут по умолчанию — 5 секунд. Ошибка, таймаут или некорректный timeout (не положительный, не конечный либо больше часа) пропускают in-app. Используйте отменяемый async API; не блокируйте поток.
- После ожидания проверяются экран, presentation lock и ревизия пользователя. `setUser` и `lockPresentation` инвалидируют ожидающий показ, даже если затем восстановлено прежнее состояние. При навигации внутри одного контроллера блокируйте показ через `lockPresentation`. После разблокировки нужен новый view/trigger.
- Пропущенный in-app не отправляет impression/visible impression; content-loaded сохраняет семантику загрузки. Удалённые слоты не монтируются. В своём builder отправляйте клик через `sendProductEngagement`.
- Используйте recently purchased без fallback на непокупавшиеся товары. Правила доставки/отмены/возврата проверяет API eligibility. Запрашивайте кандидатов с запасом: SDK не восполняет удалённые товары.
- Перед запуском проверьте пользователя в `/choose`. Клиентский статус отзывов должен принадлежать текущему аккаунту.

## Закрытие in-app из обычного ProductViewBuilder

Публичный `dismissInApp(contentId:completion:)` закрывает только показанный SDK in-app с указанным `contentId`: modal, bottom sheet, full screen, snackbar или tooltip. Inline-контент не закрывается. Тип и сигнатура `ProductViewBuilder` не меняются.

В обработчике кнопки сначала отправьте product click, затем запросите закрытие:

```swift
GravitySDK.instance.sendProductEngagement(engagement:
    ProductClickEngagement(slot: slot, content: content, campaign: campaign))
GravitySDK.instance.dismissInApp(contentId: content.contentId) { dismissed in
    if dismissed { onOpenReview(sku) }
}
```

При успешном закрытии completion вызывается на UI-потоке после анимации и удаления in-app с результатом `true`. Если контент не показан, уже закрывается/закрыт, отсутствует или накрыт экраном приложения, completion получает `false` без ожидания закрытия. При повторном клике пока идёт закрытие возвращается `false`, чтобы не открывать форму дважды. Close-событие отправляет SDK один раз; вручную отправлять его не нужно. Если нужен переход и при отсутствии in-app, обработайте `false` в своей навигации.

Метод сам не отправляет product click. Кнопку отзывов по-прежнему выбирайте по кампании и используйте текущий builder для обычных рекомендаций.
