# Container memory

Alerts: ContainerMemoryNearLimit

**What it means.** A container has held more than 90 % of its memory limit in anonymous memory for 10 minutes
(ADR 0029): heap, stacks, buffers, memory no page cache can give back. Next is an OOM kill. Docker's own figure
(`docker stats`, the second panel) counts the active page cache too, which the kernel drops first: in the 2 h soak it
kept logistics, notification, the gateway and two databases at 89 to 100 % of their limits without any of them being
in danger, so it is shown, not alerted on.

**Check.** [Runtime](http://127.0.0.1:3000/d/runtime): which container; for a JVM, heap against non-heap, and whether heap falls after GC
(a high but flat line is the JVM keeping what it was given; a line that only climbs is a leak).

**Fix.** A JVM that sits high but stable: fine, its heap is sized from the limit. A climbing one: take a heap dump
(`jcmd` from a JDK image on the same network) before it dies, and restart it. A database: anonymous memory is its connections' work memory; its shared buffers are capped at a quarter of its limit (`POSTGRES_SHARED_BUFFERS`). Raise a
limit only with a new measurement (ADR 0029). **Escalate** to the service's owner for a leak.
