# Fondation widget spec v1

A Fondation widget is a Home Screen widget on the user's iPhone or iPad, written as JSON. It is data,
never code. You save it with `widget_save`; the daemon validates it, reads its data sources on the Mac
every `refreshMinutes`, and the phone draws it with WidgetKit in small, medium and large.
Start from a template (`widget_templates`) when one is close, and change it.

## Shape

```json
{
  "id": "optional: give it to change a saved widget",
  "name": "Trip countdown",
  "description": "One line: what it shows.",
  "refreshMinutes": 30,
  "style": { "theme": "sunset", "texture": "grain" },
  "state": { "done": false },
  "sources": { "trip": { "kind": "static", "value": { "city": "Tokyo", "date": "2027-03-14T09:00:00-07:00" } } },
  "actions": { "checkIn": { "kind": "open", "url": "https://example.com/check-in" } },
  "layouts": { "small": { "type": "vstack", "children": [] }, "medium": {}, "large": {} }
}
```

Give a layout for each family the user will use (all three is best). A family with no layout falls back to
the closest one. Content area: small 138x138 pt, medium 332x138, large 332x350 (the system adds 16 pt margins).
Each family is its own design: small shows the one key value; medium adds a shape or 2 to 3 rows; large adds
a chart or a list. Do not squeeze the large tree into small.

## Look

`style.theme` picks a curated palette with light and dark variants: `paper` (warm white), `midnight` (deep
navy), `ocean` (blue), `sunset` (coral to orange), `forest` (green), `lime` (bright lime, dark ink), `grape`
(violet), `sand` (beige), `rose` (pink), `graphite` (dark gray), `sky` (light blue), `mint` (aqua). Each gives a
gradient ground, an ink, a tint and the colors `ink2`, `surface` and `onTint`. `style.texture` adds a faint
`grain`, `dots` or `lines`. `style.background`, `style.tint` and `style.ink` override the theme. Pick the theme
that fits the subject (ocean for tides, sunset for trips) and use one widget, one theme.

Type scale (use these sizes only, on a 4 pt grid for spacing and padding: 4, 8, 12, 16):
- eyebrow: 11 semibold, `textCase: uppercase`, `tracking: 1.2`, color `ink2`.
- detail: 13 medium, `ink2`. Body: 15 semibold. Stat: 17 to 28 semibold, `design: rounded`.
- hero: 44 to 72 bold rounded, `tracking: -1.5` (or -2.5 from 56), `monospacedDigit`, `accentable: true`.
  Small widgets: hero 44 to 52; medium 48 to 56; large 56 to 72.
Keep the hero and data marks in the tint; everything else in ink and `ink2`. Tiles use `background: "surface"`
and `cornerRadius: 12`.

## Bindings

Any string can hold `{{path}}`. A string that is only one binding keeps the value's type (a number, an array);
otherwise the value is written into the text. Paths:
- `data.<source>...`: what a source returned, with `.field` and `.0` for array items.
- `state.<key>`: the widget's state.
- `item...`: the current item inside a `list`.
- `now`: the time of the rendered entry (ms).

Filters after a `|`: `count` (array length), `first`, `last`, `max`, `min`, `sum`, `round`, `fixed1`,
`percent` (0.42 to "42%"), `upper`, `lower`, `days` (whole days from now until a date), `not`, `deg` (63.4 to
"63°"), `hour` (a date to "3 PM"), `weatherSymbol` and `weatherText` (a WMO weather code, as Open-Meteo gives,
to an SF Symbol name and to words).
Example: `"{{data.inbox | count}} unread"`, `"{{data.trip.date | days}}"`.
Dates are ISO 8601 strings or milliseconds since 1970.

## Nodes

Every node is `{ "type": ..., ...props }`. Containers take `"children": [nodes]`.
- `vstack` `{align: leading|center|trailing, spacing}`, `hstack` `{align: top|center|bottom|firstTextBaseline, spacing}`,
  `zstack` `{align: center|topLeading|top|topTrailing|leading|trailing|bottomLeading|bottom|bottomTrailing}`.
- `spacer` `{minLength}`, `divider`.
- `text` `{text}`.
- `symbol` `{name, rendering: multicolor|hierarchical|palette, palette: [colors]}`: an SF Symbol name
  (`checkmark.circle.fill`, `airplane`, `water.waves`, `envelope.badge`). Weather glyphs look best multicolor.
- `date` `{date, style: time|date|relative|timer|offset|weekday|dayMonth|hour, timeZone}`: `"date": "now"` with
  `style: "time"` and a `timeZone` such as `"Asia/Tokyo"` is a world clock; `relative` and `timer` tick live.
- `clock` `{timeZone}`: an analog clock face (give it `width` and `height`); it dims at night.
- `ring` `{value, total, lineWidth, color, track, children}`: a progress ring with its children in the middle.
- `bar` (or `progress`) `{value, total, height, color, track}`: a capsule progress bar.
- `gauge` `{value, min: 0, max: 1, label, style: circular|linear}`.
- `chart` `{data, kind: bar|line|area, color, lineWidth, axes: false, highlight: index, mark: index|"last"|"now",
  goal: y}`: data is an array of numbers or of `{x, y}`. `area` draws a soft gradient under a smooth line;
  `mark` puts a dot and a dashed rule on one point (`"now"`: the current hour of 24 hourly values); `goal` is a
  dashed line.
- `shape` `{shape: rectangle|roundedRectangle|circle|capsule, fill: color}`: color blocks, dots, bars.
- `button` `{action, label, symbol, style: plain|bordered|prominent|circle, tint}`: runs one of `actions`.
  `prominent` is a filled capsule in the tint, `circle` a round icon button. Give the main button `height: 36`
  and `maxWidth: "infinity"`; never below 32x32. A button whose action is `open` is drawn as a link.
- `link` `{url, children}`: tapping opens the URL (https, or `fondation://thread/<id>`).
- `list` `{id, items, item, limit, spacing, empty}`: draws `item` (a node) for each element of `items` (a
  binding to an array), at most `limit` rows (a number or `{small, medium, large}`), with `dividers: true`
  for hairlines between rows. With a `page` action the rows page by `limit`.

Props every node takes: `font` (a size in pt or largeTitle|title|title2|title3|headline|subheadline|body|callout|
footnote|caption|caption2), `weight` (light|regular|medium|semibold|bold|heavy|black), `design`
(default|rounded|monospaced|serif), `tracking`, `color`, `background` (a color or `{linear: [colors]}`),
`cornerRadius` (continuous corners), `padding` (a number or
`{top,bottom,leading,trailing,horizontal,vertical}`), `width`, `height`, `maxWidth` / `maxHeight` (a number or
"infinity"), `frameAlign`, `opacity`, `lineLimit`, `minScale`, `monospacedDigit`, `textAlign`, `textCase`
(uppercase|lowercase), `rotation` (degrees), `accentable` (true: stays in full
tone on a tinted Home Screen; give it to the hero), `when` (shown only when the binding is truthy), `unless` (hidden when truthy), `privacy`
(true: redacted on a locked phone), `accessibilityLabel`.

Colors: `#RRGGBB`, `#RRGGBBAA`, `{ "light": ..., "dark": ... }`, or a name: primary, secondary, tertiary, accent,
background, fill, separator, ink, ink2, surface, tint, onTint, red, orange, yellow, green, mint, teal, cyan, blue, indigo, purple, pink,
brown, gray, white, black, clear. `ink`, `ink2`, `surface`, `tint` and `onTint` come from the theme.

## Sources (read on the Mac by the daemon)

- `{ "kind": "static", "value": any }`: constants (a trip, a list of exercises).
- `{ "kind": "http", "url": "https://...", "pointer": "/predictions", "pluck": "v", "limit": 24, "headers": {} }`:
  GET, 10 s, 512 KB. JSON is parsed; `pointer` picks a part (RFC 6901), `pluck` maps each array item to one field
  (numeric strings become numbers), `limit` keeps the first items. Use public APIs with no key. Never put a
  secret in a URL or header.
- `{ "kind": "command", "command": "gh api notifications --jq length", "cwd": "~/code/app", "timeoutSeconds": 20 }`:
  runs with `sh -c` on the Mac (the user's PATH). Stdout that parses as JSON is JSON, else trimmed text. This
  is how a widget reads Gmail, Slack, GitHub, calendars or local files: through a CLI or a script the user has.
  Same `pointer`, `pluck`, `limit` as http. `cwd` is a whole path (from `/` or `~/`) that exists; without it,
  the home folder.
  Outside Full access, the user sees the commands of the widget (sources and buttons) on one card, once. A new
  command, or another folder, asks again; a refresh does not. After a "Not now", nothing is saved.
- `{ "kind": "fondation", "query": "threads" }`: `{running, waiting, failed, total, items: [{title, state, url}]}`;
  `"usage"`: the subscription limits report of `/api/usage/limits` (`{pools: [{label, accounts: [{windows: [{label,
  remaining}]}]}]}`).

A failing source keeps its last value; its error is returned by `widget_save` and `widget_preview`.

## Actions (buttons)

- `{ "kind": "set", "key": "done", "value": true }`, `{ "kind": "toggle", "key": "done" }`,
  `{ "kind": "increment", "key": "glasses", "by": 1, "min": 0, "max": 20 }`, `{ "kind": "reset" }` (state back to its saved values).
- `{ "kind": "page", "list": "inbox", "by": 1 }`: next (or with -1, previous) page of a list.
- `{ "kind": "refresh" }`: read the sources again now.
- `{ "kind": "command", "command": "...", "refresh": true }`: run a command on the Mac (then refresh).
- `{ "kind": "open", "url": "https://..." }`: open a page or app.

State changes show at once on the phone and are saved by the daemon.

## Rules

- Keep it glanceable: one hero value, real words, no "Updated at" line. Use the user's language.
- Every action the user asked for needs a button in medium and large; the main one in small too.
- At most 160 nodes per family, 8 sources, 12 actions, 16 KB of state.
- After `widget_save`, tell the user to long-press the Home Screen, add the Fondation "Custom widget", and pick it.
