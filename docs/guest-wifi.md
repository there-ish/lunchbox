# Using guest Wi-Fi safely, through your box at home

Your Family Cloud box can be your own private connection when you're away. On guest Wi-Fi (a caravan
park, hotel or café), your phone or laptop sends everything through the box at home. The Wi-Fi's owner
then sees only a connection to Tailscale, not which sites you visit. Sites see your home internet
address.

It's off until you turn it on. It costs nothing extra.

## Turn it on (once)

1. Open the support panel (the **Box status** tile on your Homepage) and sign in.
2. Under **Private connection when you're away**, tap **Turn on**.
3. The panel then says it's waiting for approval. Open the
   [Tailscale console](https://login.tailscale.com/admin/machines), find the box, open **⋯ → Edit route
   settings**, and tick **Use as exit node**. Save.
4. Back in the panel, it now says **On and ready**.

## Use it when you're away

1. Join the guest Wi-Fi and sign in to its page first (the page with the terms or the room number).
   Do this with Tailscale's exit node off: the sign-in page can't load through the box.
2. Open the Tailscale app, tap **Exit node**, and choose the box.
3. In the same menu, turn **Allow local network access** off, so nothing else on the guest Wi-Fi can
   reach your phone or laptop.
4. To check it's working, visit a "what's my IP" site: it shows your home internet address.

When you're home, set the exit node back to **None**. Leaving it on at home works, but it sends
everything the long way round for no benefit.

## Good to know

- **Speed:** it's as fast as your home internet's upload speed, which is usually much slower than its
  download speed. Browsing, email and music are fine. Video calls and streaming may be slower than usual.
- **Overnight:** the box's backup uploads between 2am and 5am and shares that upload speed.
- **Home must be on:** if the power or internet is off at home, the exit node doesn't work. Set the exit
  node to **None** to get online directly.
- **If a page won't load:** set the exit node to **None**, then pick the box again. On mobile data,
  disconnecting and reconnecting in the Tailscale app also helps.
- **Turn it off for good:** in the panel, tap **Turn off**. The box then stops offering itself.
