# Verity Images Design System

## 1. Identity

The site opens with "Pull it. Then prove it." and does exactly that: find an image by logo or name,
copy a digest-pinned pull command, and find the commands that check it in the same panel. A pink
field, plum ink, a white sheet with rounded shoulders, and a crimson V drawn as a tick make it
recognizable without borrowing another product's look. There is no account, paid tier, or sign-up path.

The primary visitor is a platform engineer choosing a trusted base image. Product facts and binding
wording live in `PRODUCT.md`.

## 2. Color

Tokens live on `:root` in `site/styles.css`. Each uses `light-dark()`, so one block carries both
themes. `color-scheme` follows the system unless `<html data-theme>` forces `light` or `dark`. No
component uses a literal color.

| Token | Light | Dark | Use |
|---|---|---|---|
| `--field` | `#f6b6ca` | `#5a1230` | Header, hero, footer |
| `--ink` | `#430b20` | `#ffe9f0` | Text |
| `--page` | `#ffffff` | `#1d070f` | Main sheet, inputs |
| `--tile` | `#fdf1f5` | `#30101c` | Logo tiles |
| `--muted` | `#6f3148` | `#dcaabb` | Secondary text |
| `--rule` | `#ecd3dc` | `#47202e` | Decorative row lines only |
| `--edge` | `#a3627b` | `#b0748a` | Control borders |
| `--selected` | `#f6b6ca` | `#74203f` | Selected tile or row |
| `--mark` | `#d9265f` | `#ff6f9f` | The tick, copy confirmation |
| `--focus` | `#a8123f` | `#ffb3cb` | Focus ring |
| `--logo` | `#000000` | `#ffffff` | Project logos |
| `--panel` | `#430b20` | `#f6b6ca` | Command panel |
| `--action` | `#f6b6ca` | `#430b20` | Main copy button |

`--on-mark`, `--panel-ink`, `--panel-muted`, and `--on-action` are the text colors on those fills.
The lowest measured text contrast is 4.78:1 in light and 6.68:1 in dark, both on the copy
confirmation. `--rule` must never bound a control or carry text.

## 3. Typography

Fonts are self-hosted in `site/fonts` under the OFL; the site makes no third-party requests.

- Gabarito, 400 to 700, for everything except commands.
- Geist Mono, 400, for commands, digests, and code only.
- Hero 72px (50px on phones), Trust hero 60px (42px), section headings 32 to 36px, body 16px, Trust
  prose 17px / 1.6 at 70ch. Text never falls below 13.5px.

## 4. Layout

- Hero on the field, then one sheet with 32px top corners. Gutters are 40px, 16px on phones.
- Catalog: controls, then results on the left and a sticky 400px command panel on the right. The
  panel comes first in the DOM so the keyboard reaches it before the long list.
- Below 1180px the panel is 340px and the list drops its category column. Below 860px the panel
  becomes a copy bar fixed to the bottom that opens upward, and rows become two-line entries.
- Trust: a sticky contents list beside the prose, stacked below 860px.

## 5. Components

- **Tick mark**: a single stroked path, also used in `site/logo.svg`. It must not run under text.
- **Search**: a pill field. Enter copies the selected image's pull command, arrows move the
  selection, Escape clears, `/` focuses it.
- **Logo tile**: logo, name, version, copy button. Only images with an entry in `site/logos.js`.
- **List row**: name, version, category, known unfixable findings, rebuild date, copy button. Every
  image without a logo appears here.
- **Command panel**: versions, then Pull, Signature, SBOM, and Provenance commands, one main copy
  button, the facts, and a disclosure with tags and the build record. Keyboard selection moves
  focus to the panel; Escape returns it.
- **Pill**: choices with `aria-pressed`, and secondary buttons.
- **Copy confirmation**: names the image and version that was copied, or shows the command to copy by hand when copying is blocked.

### Project logos

Draw logos in plain black or white, never tinted. Read the owner's trademark rules before adding
one: many owners forbid logo use without permission, and those images stay in the list. Record
licensed artwork in `site/logos.txt`.

## 6. Motion

One motion: the copy confirmation slides up. `prefers-reduced-motion: reduce` removes it.

## 7. Accessibility

- WCAG 2.2 AA: 4.5:1 text, 3:1 control borders and focus rings.
- Buttons, menus, and navigation links are at least 44px in both directions.
- Every task works by keyboard, at 375px, and at 200% zoom, with no horizontal overflow.

## 8. Accepted debt

| Item | Location | Why accepted | Exit |
|---|---|---|---|
| Client-rendered records | `site/app.js` | Pages adds the catalog after the site is assembled, so a static client keeps the image pipeline separate. | Render at build time if image pages need search indexing. |
| Inline theme script | `site/index.html`, `site/trust.html` | Applies the saved theme before first paint. | Add a hash if a Content-Security-Policy is introduced. |
| Hand-kept logo map | `site/logos.js` | Trademark rules need a human decision for each logo. | None planned. |
