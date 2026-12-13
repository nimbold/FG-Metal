// Session totals. Only subtract timestamps within the same stage and epoch.
// Presentation callbacks can arrive out of order. Count these separately
// and never move the time watermark backwards.
typedef enum {
    R217Source, R217Dispatch, R217Display, R217DrawableWait, R217CopyWait,
    R217GenerationGpu, R217SourceAge, R217StageCount
} R217Stage;
typedef struct {
    uint64_t epoch, last, samples, late, over33, over50, over100, maxNs, maxSequence;
} R217Interval;
static pthread_mutex_t r217TimingLock = PTHREAD_MUTEX_INITIALIZER;
static R217Interval r217Intervals[R217StageCount];

static void r217Measure(R217Stage stage, uint64_t epoch, uint64_t sequence, uint64_t ns) {
    pthread_mutex_lock(&r217TimingLock);
    R217Interval *m = &r217Intervals[stage];
    if (stage <= R217Display) {
        if (epoch < m->epoch || (epoch == m->epoch && ns <= m->last)) {
            ++m->late;
            pthread_mutex_unlock(&r217TimingLock);
            return;
        }
        uint64_t previous = m->last;
        m->last = ns;
        if (epoch != m->epoch) {
            m->epoch = epoch;
            pthread_mutex_unlock(&r217TimingLock);
            return;
        }
        ns -= previous;
    }
    ++m->samples;
    m->over33 += ns >= 33000000;
    m->over50 += ns >= 50000000;
    m->over100 += ns >= 100000000;
    if (ns > m->maxNs) {
        m->maxNs = ns;
        m->maxSequence = sequence;
    }
    pthread_mutex_unlock(&r217TimingLock);
}

// Count completed pump SOURCE-to-SOURCE intervals, even when a midpoint
// was never queued. Exclude startup, the OFF drain and cross-epoch pairs.
typedef struct {
    uint64_t epoch, lastSource, midpointB, pairs, covered, run, longest;
} R217Coverage;
static R217Coverage r217Coverage;

static void r217TrackDispatch(uint64_t epoch, BOOL internal, uint64_t a, uint64_t b) {
    pthread_mutex_lock(&r217TimingLock);
    R217Coverage *c = &r217Coverage;
    if (epoch > c->epoch) *c = (R217Coverage){.epoch = epoch};
    if (epoch == c->epoch) {
        if (internal) {
            c->midpointB = a == c->lastSource ? b : 0;
        } else {
            if (c->lastSource) {
                ++c->pairs;
                if (c->midpointB == b) {
                    ++c->covered;
                    c->run = 0;
                } else {
                    ++c->run;
                    c->longest = MAX(c->longest, c->run);
                }
            }
            c->lastSource = b;
            c->midpointB = 0;
        }
    }
    pthread_mutex_unlock(&r217TimingLock);
}

static void r217ReportIntervals(void) {
    static const char *names[] = {"sourceGap", "dispatchGap", "displayGap",
                                   "drawableWait", "copyWait", "generationGpu", "sourceArrivalToDispatch"};
    R217Interval snapshot[R217StageCount];
    pthread_mutex_lock(&r217TimingLock);
    memcpy(snapshot, r217Intervals, sizeof(snapshot));
    const R217Coverage c = r217Coverage;
    pthread_mutex_unlock(&r217TimingLock);
    logLine("R217_COVERAGE epoch=%llu pumpPairs=%llu withMidpoint=%llu "
            "withoutMidpoint=%llu longestMissingRun=%llu complete=%s",
            c.epoch, c.pairs, c.covered, c.pairs - c.covered, c.longest,
            !c.pairs ? "NO_SAMPLES" : c.covered == c.pairs ? "YES" : "NO");
    for (int i = 0; i < R217StageCount; ++i) {
        R217Interval m = snapshot[i];
        logLine("R217_INTERVAL stage=%s samples=%llu atLeast33ms=%llu atLeast50ms=%llu "
                "atLeast100ms=%llu maxNs=%llu maxSequence=%llu lateOrDuplicate=%llu",
                names[i], m.samples, m.over33, m.over50, m.over100, m.maxNs, m.maxSequence, m.late);
    }
}
