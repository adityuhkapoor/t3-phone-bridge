# Pure-Cellular (Cell #3) One-Tap Recipe

When **Wi-Fi is OFF** and **Personal Hotspot is OFF**, iOS restricts direct local loopback access to `remotepairingdeviced:49152`.
Passkey auth, WSS, and ReplayKit screen streaming still work immediately in **Screen-Only** mode. To unlock full WDA tap/control with zero VPN:

## Option A — Auto-Hotspot Shortcut (Zero VPN, Fastest)
Open **Shortcuts** and create a shortcut (`T3 Go`):
1. **Set Personal Hotspot** → **On**
2. **Start T3 Debug** (from `T3 Bridge`)

Bind `T3 Go` to your **Action Button** (iPhone 15 Pro / 16 Pro) or Siri. Turning Hotspot on creates `bridge100` in under 0.5 seconds, transitioning Cell #3 directly into Cell #2 (`0 ms` local pairing tunnel).

## Option B — Loopback VPN (`Clash Mi`)
If your carrier plan blocks Personal Hotspot, import `clash-mi-loopback.yaml` into **Clash Mi** (App Store `id6744321968`) and pair with `SHORTCUTS_AIRPLANE_FLIP.md`. Direct internet stays live and Tailscale VPN is not needed when your gateway uses public HTTPS (Tailscale Funnel / Cloudflare Tunnel / Caddy).
