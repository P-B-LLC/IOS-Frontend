# Rytivo Blade

The approved design for the testing branch is [02 Blaze on white](rytivo-blade-blaze.svg).

![Blade app icon preview](rytivo-blade-blaze-icon-preview.png)

The two-piece R and lowercase **rytivo** wordmark use Blaze orange
(`#FF6000`) in both appearances. The wordmark keeps Nunito Sans SemiBold,
−1% tracking and the 112-point mark / 8-point gap / 66-point type ratio.
The logo stays left-to-right in translated interfaces and its accessible
name remains “Rytivo.”

## Active assets

- `Assets.xcassets/RytivoLogoMark.imageset` uses the two paths from the
  approved SVG on a transparent 256 × 256 canvas, without the icon inset.
- `Assets.xcassets/RytivoBrandInk.colorset` supplies the matching wordmark color.
- `Assets.xcassets/AppIcon.appiconset/Rytivo-AppIcon-1024.png` is the approved
  opaque 1024 × 1024 RGB export. The white background and 24-pixel inset
  come from the source SVG. iOS supplies the corner mask.

Asset-catalog paths above are relative to `IOS Frontend/IOS Frontend`.
`approved-brand-assets.json` records the vector source and normalized export
hashes. The [Essential Runner design](https://www.figma.com/design/FbMNgG8cuZfrRFzQTtIVCy?node-id=527-17415)
and Momentum Loop assets remain historical references.

## Scope and verification

The shared logo appears on the welcome and sign-in screens, Training, Food,
Calendar and workflow headers. The Create Account header, loading screen
and Settings use the R alone.

Run `python3 Scripts/check-brand-assets.py` and
`bash Scripts/test-account-safety.sh` to check the exports and Swift references.
Review the rendered screens in the simulator as well.

For a real-app simulator build, use the existing build path:

```bash
INSTALL_SIMULATOR=1 bash Scripts/validate-home-refresh.sh
```

It retains the installed app's configured API origin when available. A new
simulator requires an explicitly configured HTTPS testing origin; no backend
is deployed by this command. Before promotion, check the installed home-screen
icon, welcome, sign-in, Create Account, Training, Food, Calendar and Settings in light/dark,
narrow widths, larger text, Arabic and VoiceOver. Keep the change on the shared
testing branch until explicitly approved for release.
