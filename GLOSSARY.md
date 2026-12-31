# Service connection

Language for the app's relationship with its background agent.

## Language

**Service connection**: the app-owned relationship with the background agent,
including synchronization, repair, and suspension.

**Connection epoch**: the service connection's locally owned freshness identity,
replaced on invalidation and distinct from the agent's revision.

# Backend playback

Language for the backend's audio playback engine and coordinator boundary.

## Language

**Playback controller**: the concrete stateful backend playback engine that
owns audio scheduling, buffering policy, time-stretching, fades, and remote
media integration without owning transcript text or timing alignment.

**Playback output port**: the ordered `Output` callback stream emitting state
changes, playback failures, and external control notifications from the playback
controller to the backend coordinator.

# Backend synthesis

Language for the backend's speech synthesis engine and model boundary.

## Language

**Synthesis engine**: the concrete backend module that turns a speech request
into streamed audio events (chunking, article-voice anchoring, conditioning,
retry, and idle unload).

**Speech-model port**: the seam at which a loaded speech-model session
generates samples, fits text, and quiesces (live MLX adapter in production,
scripted adapter in tests).

# Backend speech queue

**Speech queue** is the backend owner of speech job ordering, long-text
confirmation, job status, and journal recovery. It reconciles pending history
when a speech job fails or is canceled.

# Model installation

## Language

**Staged file**: a model or dependency file held in a partial directory before
publication.

**Managed dependency**: a companion download listed in the bundled catalog and
stored in the shared model cache.

**Model installation session**: the backend module that owns one in-flight
model acquisition (catalog install, managed-dependency repair, or local
import), including single-flight, stale-progress fencing, the verifying tail,
and the published download progress and installed set. A model enters the
published installed set only after that tail stamps verification.
Text-processor preparation is part of the tail and is not a managed
dependency.
