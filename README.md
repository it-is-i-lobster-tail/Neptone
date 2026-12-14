# Neptone

## Dedicated NeptoneD media ports

The default is one enrolled API address. If your server has dedicated
media pools, use **Settings → NeptoneD → Media Ports**. Enter only the
ports supplied by your operator. For example, enter 8451 for Audiobooks
and leave Music and Podcasts blank to route only audiobook requests to
a separate pool. The standard three-port preset uses 8451, 8452 and 8453.

The host, pinned root, server name and device identity are unchanged.
New requests use the selected port, including playback. Shared operations
such as search, sync and offline downloads use the main port. A failed
dedicated connection does not retry on another port. To return to an
all-in-one or hybrid server, select **Use Main Port for All** and save.
