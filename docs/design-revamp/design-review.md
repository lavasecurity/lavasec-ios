# Interface engineering review

Read this with the [implementation contracts](README.md) before changing a screen. Current source and executable tests determine shipped behavior.

## Shared ownership

- Describe the user's task, then use the smallest composition that supports it. Keep copy concise and understandable without network expertise.
- Equivalent functions share atomic implementation, including when nested inside larger panels. Shared tokens alone do not establish reuse.
- Call out each visible or interaction change in the PR, including changes introduced by native status logic. Describe the previous behavior, the new behavior and why it is needed. Extend the owning scaffold and test both the new case and its unchanged siblings.
- Screen modules arrange shared primitives. Foundation tokens, native palette/type owners and RN scaffolds own paint, typography, control geometry, disabled states and motion.
- Native navigation owns headers, Back, Close, tabs and system tool chrome. Each route has one header and one ordinary page scroll. Compare intermediate transitions and cancellation as well as settled screens.
- Catalog sheets keep results as the native sheet's direct first child, with fixed search/category controls beside it. On iOS 26+, those controls extend the results' native scroll-edge effect through the shared header; a separate opaque strip must not hide scrolling content. Preserve the same hierarchy through loading, empty searches and returning from custom entry.
- Settings introductions, rows, helper copy, selectors and disclosure accessories use their existing shared families. Keep controls and explanations distinct, and preserve explicit opt-in and confirmation semantics.
- Discovery dots replace the navigation glyph in the same centered accessory slot. Seen/unseen state keeps the slot width and row text alignment unchanged, including Guard's Explore entry and Explore's destination rows.
- Panel scaffolds separate an inset explanation from its first action/control row, and separate subsequent visible rows, with the shared inset divider. Conditional rows and fragments follow the same rule; explanatory paragraphs stay together and no trailing divider is added.
- Primary, panel and secondary actions share their label, wrapping, minimum target and interaction owners. Role colors remain semantic differences.
- Pending actions keep their accepted paint and label position while blocking repeated input. Actions that supply a busy state reserve the same progress space while idle.
- Repeated benefits, summary tiles and chart legends share their corresponding outer treatment and text roles. Display real proportions and preserve empty/unavailable meanings.
- Category and count glyphs use the scaffold's primary/secondary palette by default. Charts opt into outcome colors that match their plotted values, and the Filters overview uses canonical orange for blocking rules and green for allowed exceptions. Zero and unavailable counts retain the subdued treatment.
- Filter identity and unchanged rows stay stable across reading, editing and pending operations. A confirmation follows the actual operation's success.
- Security policy selects privacy covers. All-off pages retain their ordinary presentation through read refresh; loading is not a security choice. See the [lifecycle contract](../testing/background-privacy-settings.md).

Use these concrete owners when changing a shared atom:

| Atom | Canonical owner |
| --- | --- |
| RN row body and accessory | `Row`, `RowContent`, `RowAccessory` in [primitives.tsx](../../ReactNative/review/primitives.tsx) |
| RN list-row composition | `ListRow` in [scaffold.tsx](../../ReactNative/review/scaffold.tsx) |
| Row title and supporting text | `LavaRowLabel` in [row-content.tsx](../../ReactNative/src/row-content.tsx) |
| Selection state and control | RN `Choice` in [primitives.tsx](../../ReactNative/review/primitives.tsx); native `LavaSelectableRow` in [LavaSelectableRow.swift](../../LavaSecApp/LavaDesignSystem/LavaSelectableRow.swift) |
| Typography roles | RN `Copy` in [primitives.tsx](../../ReactNative/review/primitives.tsx); native `LavaTypography` in [LavaTokens.swift](../../LavaSecApp/LavaDesignSystem/LavaTokens.swift) |
| RN primary, panel and secondary actions | `LavaActionButton` in [components.ios.tsx](../../ReactNative/src/components.ios.tsx) |
| Guard panel and protection controls | `ProtectionHero` and `GuardActions` in [story-scaffold.tsx](../../ReactNative/review/story-scaffold.tsx) |
| Settings disclosure | `SettingsDisclosure` in [settings-scaffold.tsx](../../ReactNative/review/settings-scaffold.tsx) |
| Benefit scenes | `BenefitScene` in [plus-scaffold.tsx](../../ReactNative/review/plus-scaffold.tsx) |

## Guard panel actions

[GuardStatusPresentation.Actions](../../Sources/LavaSecKit/GuardMaterialPresentation.swift) selects the layout. Use one primary pill for Turn on, Turn off and Resume now. **Reconnect is the only exception.** Keep the recovery pill first and put a secondary Turn off directly below it so people can stop protection while it retries. A recovery color, headline, translated label or error alone never adds a control.

`GuardScreen` passes the native projection and command handler directly to `ProtectionHero`. Keep pause and its accessibility actions on the pill alone. Keep the accepted layout, label and tone until release, with both controls inert during configuration. Setup and preview keep one destination button.

For a layout change, update the status matrix, bridge contract and rendered panel tests together. Run `npm test` under `ReactNative` and the Swift package tests. The design check rejects screen-owned wrappers and action slots. The component tests check the entire panel, including button order, roles and commands.

## Review a complete journey

Compare the changed atom with its closest siblings and audit every adopter. Check light/dark appearance, Dynamic Type, portrait/landscape, keyboard and iPad layouts. Verify navigation, dismissal, cancellation, pending/error feedback, persistence and accessibility using the full app as well as isolated components.

Source checks establish wiring and policy, not rendered fit or device behavior. Record fresh build/render evidence separately from implementation claims. Dated planning, release trials and review receipts belong in infra, outside the public source tree.
