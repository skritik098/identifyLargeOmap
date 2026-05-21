# Finding the Large OMAP Object Behind a Bucket Index — Manual Runbook (one PG at a time)

This runbook explains how to identify which RGW bucket is causing a **large OMAP**
warning, working on **one placement group (PG) at a time**. It relies on **deep-scrub
and the cluster log** rather than listing objects, so it is safe to run on a busy
production cluster.

NOTE: Ensure that the cluster deep-scrubbing should be enabled as that is only operation which provide the actual details on large OMAP objects in the cluster.

> **Why this approach:** Listing a whole index pool (`rados ls`) can enumerate millions
> of objects and put load on the cluster. A deep-scrub re-checks only the objects in a
> single PG and reports any large OMAP object directly into the cluster log. We read the
> answer from there.

Throughout this guide we assume the index pool is `default.rgw.buckets.index`.
Replace it with your actual index pool name if different.

---

## Step 1 — Pick the PG you want to investigate

First, list the PGs of the index pool ranked by how many OMAP keys they hold. This only
reads existing statistics, so it is cheap and safe.

```bash
ceph pg ls-by-pool default.rgw.buckets.index --format=json | jq -r '
  .pg_stats[] | "\(.stat_sum.num_omap_keys)\t\(.stat_sum.num_omap_bytes)\t\(.stat_sum.num_objects)\t\(.pgid)\t\(.last_deep_scrub_stamp)"' \
  | sort -nr | head
```

You will see, for each PG: the OMAP key count, OMAP byte size, object count, the PG id,
and when it was last deep-scrubbed.

**Pick the single PG with the highest OMAP key count** (the top row). Note its PG id —
for example `13.1d`. You will work on this one PG for the rest of the runbook.

> **Tip:** The `last_deep_scrub` timestamp tells you how fresh these numbers are. OMAP
> stats only refresh on deep-scrub, so an old timestamp means the real value may be even
> higher than shown.

---

## Step 2 — Record the current deep-scrub timestamp

Before scrubbing, note when this PG was *last* deep-scrubbed. You will use this to know
when the **new** scrub has finished (the timestamp changes once it completes).

```bash
ceph pg 13.1d query | jq -r '.info.stats.last_deep_scrub_stamp'
```

Write the value down, e.g. `2026-05-21T14:43:30.908592+0000`.

---

## Step 3 — Trigger a deep-scrub on that PG

```bash
ceph pg deep-scrub 13.1d
```

You will see a confirmation like `instructing pg 13.1d on osd.X to deep-scrub`.
This schedules the scrub — it does not run instantly. Move to the next step to wait.

---

## Step 4 — Wait for the deep-scrub to finish

Re-check the deep-scrub timestamp every few seconds. **When it changes from the value
you noted in Step 2, the scrub has completed.**

```bash
ceph pg 13.1d query | jq -r '.info.stats.last_deep_scrub_stamp'
```

Repeat this command roughly **every 5 seconds** until the timestamp is different from the
one you recorded. On a busy cluster the scrub may queue behind others, so this can take
anywhere from seconds to a few minutes — keep checking.

> **Alternative check:** You can also watch the debug cluster log for scrub activity:
> ```bash
> ceph log last 20 debug cluster
> ```
> Either method is fine. Do not rely on `ceph -s` for this — it will not clearly tell you
> this specific PG finished.

**Do not continue until the timestamp has changed.** If it never changes after a long
wait, the scrub did not run (the PG may be inactive or the cluster is under heavy scrub
load) — investigate cluster health before retrying.

---

## Step 5 — Give the cluster log a few seconds to populate

Once the scrub is complete, the large-OMAP finding is written to the cluster log, but it
may lag the timestamp by a few seconds. **Wait about 15 seconds** before reading the log.

---

## Step 6 — Read the large-OMAP finding from the cluster log

Search the recent cluster log for the large-OMAP entry belonging to your PG:

```bash
ceph log last 2000 cluster | grep -i "large omap object found" | grep 13.1d
```

If the PG has a large OMAP object, you will see one or more lines like:

```
... Large omap object found. Object: 13:b8a1...:::.dir.010c8429-1ab0-454d-bb63-e2d9f24fecb6.15082.12.8:head
    PG: 13.1d (13.1d) Key count: 350123 Size (bytes): 95432109
```

From this line, read off the three things you need:

- **Object name** — the part starting with `.dir.` (e.g. `.dir.010c8429-...15082.12.8`)
- **Key count** — the number of OMAP keys (e.g. `350123`)
- **Size (bytes)** — the OMAP byte size (e.g. `95432109`)

**If you get no output**, this PG had no large OMAP object on its latest scrub. Go back to
Step 1, pick the next PG down the list, and repeat.

> **Note on duplicates:** The log may show the same finding more than once (repeated log
> entries, or an older scrub still inside the last 2000 lines). They refer to the same
> object — just treat repeats of the same object name as one finding.
>
> **Note on the PG id match:** `grep 13.1d` matches the id as text. For short ids this can
> also catch similar ids (e.g. `13.1` would also match `13.1d`). If you see an unexpected
> object, confirm the `PG:` field on the line matches the PG you scrubbed.

---

## Step 7 — Find which bucket the object belongs to

The object name has the form `.dir.<MARKER>.<SHARD_NUMBER>`. The **marker** is the
bucket instance id — everything between `.dir.` and the final `.<number>`.

For object `.dir.010c8429-1ab0-454d-bb63-e2d9f24fecb6.15082.12.8`, the marker is:

```
010c8429-1ab0-454d-bb63-e2d9f24fecb6.15082.12
```

Resolve that marker to a bucket name:

```bash
radosgw-admin metadata get bucket.instance:010c8429-1ab0-454d-bb63-e2d9f24fecb6.15082.12 \
  | jq -r '.data.bucket_info.bucket.name'
```

The output is the **bucket name** causing the large OMAP. Record it.

---

## Step 8 (optional) — Validate the key count directly

Only do this if you want to confirm the number independently. It reads the keys of a
**single named object** (not the whole pool), so it is safe:

```bash
rados -p default.rgw.buckets.index listomapkeys .dir.010c8429-1ab0-454d-bb63-e2d9f24fecb6.15082.12.8 | wc -l
```

This count should be close to the **Key count** from the log line in Step 6.

---

## Step 9 — Record your findings

For the one PG you investigated, capture:

| Field        | Example value                                            |
|--------------|----------------------------------------------------------|
| PG id        | `13.1d`                                                  |
| Object       | `.dir.010c8429-1ab0-454d-bb63-e2d9f24fecb6.15082.12.8`   |
| Key count    | `350123`                                                 |
| Size (bytes) | `95432109`                                               |
| Bucket       | `my-bucket`                                              |

Then move to the next PG (back to Step 1) if you need to investigate more.

---

## What to do once you know the bucket

A large OMAP on a bucket index almost always means the bucket has outgrown its current
number of shards (often because dynamic resharding is disabled or stuck). To confirm and
plan a fix (do **not** reshard during active multipart uploads):

```bash
# How full are the shards? Anything OVER is your problem bucket.
radosgw-admin bucket limit check

# Is dynamic resharding on, and is the reshard queue stuck?
ceph config get rgw rgw_dynamic_resharding
radosgw-admin reshard list

# Per-bucket detail (object count, current shard count, bucket id)
radosgw-admin bucket stats --bucket=my-bucket
```

Resharding is the usual remedy, but treat it as a separate, planned change — it is out of
scope for this discovery runbook.

---

## Quick reference — the whole loop for one PG

```bash
POOL=default.rgw.buckets.index
PG=13.1d

# 1. note current scrub time
ceph pg $PG query | jq -r '.info.stats.last_deep_scrub_stamp'

# 2. scrub
ceph pg deep-scrub $PG

# 3. poll every 5s until the timestamp above changes
ceph pg $PG query | jq -r '.info.stats.last_deep_scrub_stamp'

# 4. wait ~15s, then read the finding
ceph log last 2000 cluster | grep -i "large omap object found" | grep $PG

# 5. resolve marker -> bucket  (marker = .dir.<MARKER>.<shard>)
radosgw-admin metadata get bucket.instance:<MARKER> | jq -r '.data.bucket_info.bucket.name'
```