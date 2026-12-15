## Turn 4: what changed

I looked at the timeline code for step **4** and found the hot path. The view rebuilt every row on each token, parsed the Markdown again, and decoded the whole page on the main thread. Here is the summary, with `inline code`, a [link](https://example.com/docs) and *emphasis* so the inline renderer has work to do.

- Rows keep a stable identity, so SwiftUI diffs only the row that changed.
- Parsed Markdown is cached per message id and source hash.
- Stream updates are applied in place from the event, not refetched.
  - Nested point: the page request stays for reconnects only.

```swift
struct TimelineRow: View {
    let item: TurnItem
    var body: some View {
        switch item.kind {
        case .assistantMessage(let text, _):
            MarkdownView(text)
        default:
            EmptyView()
        }
    }
}
```

1. Measure first.
2. Fix the biggest cost.
3. Measure again.

| Metric | Before | After | Target |
|:--|--:|--:|--:|
| Open thread | 412 ms | 96 ms | 150 ms |
| Scroll hitches | 37 | 0 | 0 |
| Stream main thread | 21.4 ms | 1.8 ms | 4 ms |
| Typing latency | 48 ms | 6 ms | 16 ms |

> Note: numbers above are from the seeded perf thread. A long closing paragraph follows so the row wraps over several lines at the default column width, which is the common case for real answers from coding agents that explain their reasoning.

## Turn 8: what changed

I looked at the timeline code for step **8** and found the hot path. The view rebuilt every row on each token, parsed the Markdown again, and decoded the whole page on the main thread. Here is the summary, with `inline code`, a [link](https://example.com/docs) and *emphasis* so the inline renderer has work to do.

- Rows keep a stable identity, so SwiftUI diffs only the row that changed.
- Parsed Markdown is cached per message id and source hash.
- Stream updates are applied in place from the event, not refetched.
  - Nested point: the page request stays for reconnects only.

```swift
struct TimelineRow: View {
    let item: TurnItem
    var body: some View {
        switch item.kind {
        case .assistantMessage(let text, _):
            MarkdownView(text)
        default:
            EmptyView()
        }
    }
}
```

1. Measure first.
2. Fix the biggest cost.
3. Measure again.

| Metric | Before | After | Target |
|:--|--:|--:|--:|
| Open thread | 412 ms | 96 ms | 150 ms |
| Scroll hitches | 37 | 0 | 0 |
| Stream main thread | 21.4 ms | 1.8 ms | 4 ms |
| Typing latency | 48 ms | 6 ms | 16 ms |

> Note: numbers above are from the seeded perf thread. A long closing paragraph follows so the row wraps over several lines at the default column width, which is the common case for real answers from coding agents that explain their reasoning.

## Turn 12: what changed

I looked at the timeline code for step **12** and found the hot path. The view rebuilt every row on each token, parsed the Markdown again, and decoded the whole page on the main thread. Here is the summary, with `inline code`, a [link](https://example.com/docs) and *emphasis* so the inline renderer has work to do.

- Rows keep a stable identity, so SwiftUI diffs only the row that changed.
- Parsed Markdown is cached per message id and source hash.
- Stream updates are applied in place from the event, not refetched.
  - Nested point: the page request stays for reconnects only.

```swift
struct TimelineRow: View {
    let item: TurnItem
    var body: some View {
        switch item.kind {
        case .assistantMessage(let text, _):
            MarkdownView(text)
        default:
            EmptyView()
        }
    }
}
```

1. Measure first.
2. Fix the biggest cost.
3. Measure again.

| Metric | Before | After | Target |
|:--|--:|--:|--:|
| Open thread | 412 ms | 96 ms | 150 ms |
| Scroll hitches | 37 | 0 | 0 |
| Stream main thread | 21.4 ms | 1.8 ms | 4 ms |
| Typing latency | 48 ms | 6 ms | 16 ms |

> Note: numbers above are from the seeded perf thread. A long closing paragraph follows so the row wraps over several lines at the default column width, which is the common case for real answers from coding agents that explain their reasoning.

## Turn 16: what changed

I looked at the timeline code for step **16** and found the hot path. The view rebuilt every row on each token, parsed the Markdown again, and decoded the whole page on the main thread. Here is the summary, with `inline code`, a [link](https://example.com/docs) and *emphasis* so the inline renderer has work to do.

- Rows keep a stable identity, so SwiftUI diffs only the row that changed.
- Parsed Markdown is cached per message id and source hash.
- Stream updates are applied in place from the event, not refetched.
  - Nested point: the page request stays for reconnects only.

```swift
struct TimelineRow: View {
    let item: TurnItem
    var body: some View {
        switch item.kind {
        case .assistantMessage(let text, _):
            MarkdownView(text)
        default:
            EmptyView()
        }
    }
}
```

1. Measure first.
2. Fix the biggest cost.
3. Measure again.

| Metric | Before | After | Target |
|:--|--:|--:|--:|
| Open thread | 412 ms | 96 ms | 150 ms |
| Scroll hitches | 37 | 0 | 0 |
| Stream main thread | 21.4 ms | 1.8 ms | 4 ms |
| Typing latency | 48 ms | 6 ms | 16 ms |

> Note: numbers above are from the seeded perf thread. A long closing paragraph follows so the row wraps over several lines at the default column width, which is the common case for real answers from coding agents that explain their reasoning.

## Turn 20: what changed

I looked at the timeline code for step **20** and found the hot path. The view rebuilt every row on each token, parsed the Markdown again, and decoded the whole page on the main thread. Here is the summary, with `inline code`, a [link](https://example.com/docs) and *emphasis* so the inline renderer has work to do.

- Rows keep a stable identity, so SwiftUI diffs only the row that changed.
- Parsed Markdown is cached per message id and source hash.
- Stream updates are applied in place from the event, not refetched.
  - Nested point: the page request stays for reconnects only.

```swift
struct TimelineRow: View {
    let item: TurnItem
    var body: some View {
        switch item.kind {
        case .assistantMessage(let text, _):
            MarkdownView(text)
        default:
            EmptyView()
        }
    }
}
```

1. Measure first.
2. Fix the biggest cost.
3. Measure again.

| Metric | Before | After | Target |
|:--|--:|--:|--:|
| Open thread | 412 ms | 96 ms | 150 ms |
| Scroll hitches | 37 | 0 | 0 |
| Stream main thread | 21.4 ms | 1.8 ms | 4 ms |
| Typing latency | 48 ms | 6 ms | 16 ms |

> Note: numbers above are from the seeded perf thread. A long closing paragraph follows so the row wraps over several lines at the default column width, which is the common case for real answers from coding agents that explain their reasoning.

## Turn 24: what changed

I looked at the timeline code for step **24** and found the hot path. The view rebuilt every row on each token, parsed the Markdown again, and decoded the whole page on the main thread. Here is the summary, with `inline code`, a [link](https://example.com/docs) and *emphasis* so the inline renderer has work to do.

- Rows keep a stable identity, so SwiftUI diffs only the row that changed.
- Parsed Markdown is cached per message id and source hash.
- Stream updates are applied in place from the event, not refetched.
  - Nested point: the page request stays for reconnects only.

```swift
struct TimelineRow: View {
    let item: TurnItem
    var body: some View {
        switch item.kind {
        case .assistantMessage(let text, _):
            MarkdownView(text)
        default:
            EmptyView()
        }
    }
}
```

1. Measure first.
2. Fix the biggest cost.
3. Measure again.

| Metric | Before | After | Target |
|:--|--:|--:|--:|
| Open thread | 412 ms | 96 ms | 150 ms |
| Scroll hitches | 37 | 0 | 0 |
| Stream main thread | 21.4 ms | 1.8 ms | 4 ms |
| Typing latency | 48 ms | 6 ms | 16 ms |

> Note: numbers above are from the seeded perf thread. A long closing paragraph follows so the row wraps over several lines at the default column width, which is the common case for real answers from coding agents that explain their reasoning.