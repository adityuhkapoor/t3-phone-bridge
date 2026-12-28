# 2-Second Airplane Mode Handshake Flip (Apple Shortcuts)

When on pure 5G cellular (Wi-Fi off), `remotepairingdeviced:49152` rejects connections on `utun` paths that iOS classifies as cellular-backed. If Gate 0 (`bridge100`) is blocked on your iOS build, use **Clash Mi** (`loopback.yaml`) with this one-tap Shortcut:

## 1. One-time Clash Mi Import
1. Install **Clash Mi** from the App Store (`id6744321968`). Zero sideload slots used.
2. Import `clash-mi-loopback.yaml` from this folder into Clash Mi profiles.
3. Toggle Clash Mi **ON** once to install the VPN configuration (do not enable Auto-Stop on cellular changes).

## 2. Create the Shortcut (`T3 5G Connect`)
Open **Shortcuts** and add these actions in order:

1. **Set Airplane Mode** → Turn **On**
2. **Wait** → **2 seconds**
3. **Set Airplane Mode** → Turn **Off**
4. **Wait** → **3 seconds** (allows 5G radio to reattach)
5. **Start T3 Debug** (provided by `T3PhoneBridge` AppIntent)

> Tip: If `T3PhoneBridge` detects `10.7.0.1:49152` only succeeds while `pdp_ip0` is down, split step 5 before step 3:
> 1. **Set Airplane Mode** → **On**
> 2. **Wait** → **2 seconds**
> 3. **Start T3 Debug** (establishes `10.7.0.1:49152` → RSD → `testmanagerd` → WDA)
> 4. **Wait** → **4 seconds**
> 5. **Set Airplane Mode** → **Off** (5G returns; existing `utun` loopback socket stays open while outbound WSS connects)

## 3. Bind to Action Button (iPhone 16 Pro)
1. **Settings** → **Action Button** → **Shortcut** → select `T3 5G Connect`.
2. Long-press the Action Button when you want a remote session.
3. Approve Face ID / Passkey once. Use any app normally while T3 Code drives WDA + reads live ReplayKit frames.
4. Tap **Stop** inside `T3PhoneBridge` (or let the 30-minute auto-expiry fire) for **0% idle battery drain**.
