package com.luna.luna

import java.util.Calendar
import java.util.TimeZone

/** Pure, local policy. A state is either empty or the record of one explicit authorization. */
internal object PerlicaLocalReminderPolicy {
    private const val HOUR_MS = 3_600_000L
    private const val DAY_MS = 24 * HOUR_MS
    private const val MAX_LATE_MS = 2 * HOUR_MS
    private const val QUIET_START = 22
    private const val QUIET_END = 7
    private val idPattern = Regex("[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")

    enum class Template(val wire: String, val text: String) {
        CHECK_IN("check_in", "嗨，过来和你打个招呼。"),
        REST("rest", "记得给自己留一点休息时间。"),
        WATER("water", "如果方便，喝口水吧。"),
    }

    enum class Phase(val wire: String) {
        ARMED("armed"), DELIVERED("delivered"), MISSED("missed"), DISMISSED("dismissed"),
    }

    enum class Miss(val wire: String) {
        EXPIRED("expired"), QUIET_HOURS("quiet_hours"), TOO_EARLY("too_early"),
        RATE_LIMITED("rate_limited"), INTERRUPTED("interrupted"),
    }

    data class Plan(
        val id: String,
        val dueAtMs: Long,
        val template: Template,
        val notify: Boolean,
        val phase: Phase = Phase.ARMED,
        val reason: Miss? = null,
    ) {
        init {
            require(isId(id) && dueAtMs in 1..(Long.MAX_VALUE - MAX_LATE_MS))
            require((phase == Phase.MISSED) == (reason != null))
        }
    }

    data class State(val lastDeliveredAtMs: Long = 0, val plan: Plan? = null) {
        init {
            require(lastDeliveredAtMs in 0..(Long.MAX_VALUE - DAY_MS))
            if (plan != null && (plan.phase == Phase.DELIVERED || plan.phase == Phase.DISMISSED)) {
                require(lastDeliveredAtMs in plan.dueAtMs..(plan.dueAtMs + MAX_LATE_MS))
            }
        }
    }

    fun isId(value: String) = idPattern.matches(value)
    fun template(value: String) = Template.values().firstOrNull { it.wire == value }
    fun allowsDelay(hours: Int) = hours == 4 || hours == 8 || hours == 24

    fun dueAt(now: Long, hours: Int, zone: TimeZone): Long {
        require(allowsDelay(hours))
        val due = now + hours * HOUR_MS
        val local = calendar(due, zone)
        val hour = local.get(Calendar.HOUR_OF_DAY)
        if (hour in QUIET_END until QUIET_START) return due
        if (hour >= QUIET_START) local.add(Calendar.DAY_OF_YEAR, 1)
        return atHour(local, QUIET_END)
    }

    fun nextAllowedAt(state: State, now: Long, zone: TimeZone): Long? {
        val last = state.lastDeliveredAtMs
        if (last == 0L) return null
        val rollingLimit = last + DAY_MS
        val candidate = maxOf(now, rollingLimit)
        val local = calendar(candidate, zone)
        val previous = calendar(last, zone)
        if (local.get(Calendar.YEAR) == previous.get(Calendar.YEAR) &&
            local.get(Calendar.DAY_OF_YEAR) == previous.get(Calendar.DAY_OF_YEAR)
        ) {
            // A fall-back day may be longer than 24 hours. Avoid a second message on it.
            local.add(Calendar.DAY_OF_YEAR, 1)
            return atHour(local, 0).coerceAtLeast(rollingLimit)
        }
        return rollingLimit.takeIf { it > now }
    }

    fun expire(state: State, now: Long): State {
        val plan = state.plan ?: return state
        return if (plan.phase == Phase.ARMED && now > plan.dueAtMs + MAX_LATE_MS) {
            miss(state, plan, Miss.EXPIRED)
        } else state
    }

    fun delivery(state: State, id: String, now: Long, zone: TimeZone, interrupted: Boolean): State {
        val plan = state.plan ?: return state
        if (plan.id != id || plan.phase != Phase.ARMED) return state
        val reason = when {
            now > plan.dueAtMs + MAX_LATE_MS -> Miss.EXPIRED
            interrupted -> Miss.INTERRUPTED
            now < plan.dueAtMs -> Miss.TOO_EARLY
            isQuiet(now, zone) -> Miss.QUIET_HOURS
            nextAllowedAt(state, now, zone) != null -> Miss.RATE_LIMITED
            else -> null
        }
        return if (reason == null) State(now, plan.copy(phase = Phase.DELIVERED))
        else miss(state, plan, reason)
    }

    fun mayNotify(plan: Plan, now: Long, zone: TimeZone): Boolean =
        plan.notify && plan.phase == Phase.DELIVERED &&
            now in plan.dueAtMs..(plan.dueAtMs + MAX_LATE_MS) && !isQuiet(now, zone)

    fun disable(state: State) = State(lastDeliveredAtMs = state.lastDeliveredAtMs)

    fun dismiss(state: State, id: String): State {
        val plan = state.plan ?: return state
        if (plan.id != id || plan.phase != Phase.DELIVERED) return state
        return state.copy(plan = plan.copy(phase = Phase.DISMISSED))
    }

    private fun miss(state: State, plan: Plan, reason: Miss): State =
        state.copy(plan = plan.copy(phase = Phase.MISSED, reason = reason))

    private fun isQuiet(now: Long, zone: TimeZone) =
        calendar(now, zone).get(Calendar.HOUR_OF_DAY) !in QUIET_END until QUIET_START

    private fun calendar(epoch: Long, zone: TimeZone): Calendar =
        Calendar.getInstance(zone).apply { timeInMillis = epoch }

    private fun atHour(calendar: Calendar, hour: Int): Long = calendar.apply {
        set(Calendar.HOUR_OF_DAY, hour)
        set(Calendar.MINUTE, 0)
        set(Calendar.SECOND, 0)
        set(Calendar.MILLISECOND, 0)
    }.timeInMillis
}
