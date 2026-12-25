// Offline JVM-only policy test: compile with PerlicaLocalReminderPolicy.kt, then run its main.
// Does not enqueue WorkManager work, touch an Android device, or use a model/API.
package com.luna.luna

import com.luna.luna.PerlicaLocalReminderPolicy as P
import java.time.Instant
import java.time.ZonedDateTime
import java.util.TimeZone

private const val ID = "11111111-1111-4111-8111-111111111111"
private const val OTHER = "22222222-2222-4222-a222-222222222222"
private const val HOUR = 3_600_000L
private val utc = TimeZone.getTimeZone("UTC")
private val shanghai = TimeZone.getTimeZone("Asia/Shanghai")
private val ny = TimeZone.getTimeZone("America/New_York")
private fun time(value: String) = Instant.parse(value).toEpochMilli()

fun main() {
    var checks = 0
    fun verify(label: String, value: Boolean) {
        check(value) { label }
        checks++
    }
    verify("only three delays", (-5..100).filter(P::allowsDelay) == listOf(4, 8, 24))
    verify("exact template", P.template("water")?.text == "如果方便，喝口水吧。" &&
        P.template("rest")?.text == "记得给自己留一点休息时间。" &&
        P.template("check_in")?.text == "嗨，过来和你打个招呼。")
    verify("reject unlisted templates", listOf("", "WATER", "water ", "\nwater", "arbitrary content").all { P.template(it) == null })
    verify("generation format", P.isId(ID) && P.isId(OTHER) && !P.isId("x") && !P.isId(OTHER.uppercase()) &&
        !P.isId("11111111-1111-1111-8111-111111111111"))

    val base = time("2026-12-23T10:00:00Z") // 18:00 Shanghai. Four hours lands on 22:00.
    verify("22:00 quiet start slides to 07:00", P.dueAt(base, 4, shanghai) == time("2026-12-23T23:00:00Z"))
    verify("late-night quiet slides to 07:00", P.dueAt(base, 8, shanghai) == time("2026-12-23T23:00:00Z"))
    verify("24h daytime unchanged", P.dueAt(base, 24, shanghai) == base + 24 * HOUR)
    verify("07:00 exactly allowed", P.dueAt(time("2026-12-23T19:00:00Z"), 4, shanghai) == time("2026-12-23T23:00:00Z"))
    verify("21:59 allowed", P.dueAt(time("2026-12-23T09:59:00Z"), 4, shanghai) == time("2026-12-23T13:59:00Z"))

    val due = base + HOUR
    val armed = P.State(plan = P.Plan(ID, due, P.Template.WATER, true))
    val empty = P.State()
    fun delivery(state: P.State = armed, id: String = ID, at: Long = due, zone: TimeZone = utc, interrupted: Boolean = false) =
        P.delivery(state, id, at, zone, interrupted)
    verify("no authority no delivery", delivery(empty) == empty)
    verify("obsolete generation cannot deliver", delivery(armed, OTHER) == armed)
    verify("too early no retry", delivery(at = due - 1).plan?.reason == P.Miss.TOO_EARLY)
    verify("expired no catch up", delivery(at = due + 2 * HOUR + 1).plan?.reason == P.Miss.EXPIRED)
    verify("expiry does not consume delivery quota", P.expire(armed, due + 2 * HOUR + 1).lastDeliveredAtMs == 0L)
    verify("read at deadline is not delivery", P.expire(armed, due + 2 * HOUR) == armed)
    verify("interrupted attempt does not retry", delivery(interrupted = true).plan?.reason == P.Miss.INTERRUPTED)
    verify("changed timezone applies quiet time at execution", delivery(zone = TimeZone.getTimeZone("GMT+11:00")).plan?.reason == P.Miss.QUIET_HOURS)
    val delivered = delivery()
    verify("committed one item", delivered.plan?.phase == P.Phase.DELIVERED && delivered.lastDeliveredAtMs == due)
    verify("duplicate cannot deliver again", delivery(delivered, at = due + HOUR) == delivered)
    verify("delivered does not expire when read", P.expire(delivered, due + 30 * HOUR) == delivered)
    verify("notify only with fresh delivered plan", P.mayNotify(delivered.plan!!, due, utc) && !P.mayNotify(armed.plan!!, due, utc))
    verify("late notification skipped", !P.mayNotify(delivered.plan!!, due + 2 * HOUR + 1, utc))
    verify("quiet notification skipped", !P.mayNotify(delivered.plan!!, due, TimeZone.getTimeZone("GMT+11:00")))
    verify("notification opt-out", !P.mayNotify(delivered.plan!!.copy(notify = false), due, utc))
    verify("wrong dismissal leaves current item", P.dismiss(delivered, OTHER) == delivered)
    val dismissed = P.dismiss(delivered, ID)
    verify("dismissal retains quota not item", dismissed.plan?.phase == P.Phase.DISMISSED && dismissed.lastDeliveredAtMs == due)
    verify("dismissal cannot resurrect", delivery(dismissed) == dismissed)
    val disabled = P.disable(delivered)
    verify("disable retains quota not plan", disabled.plan == null && disabled.lastDeliveredAtMs == due)
    verify("disable cannot resurrect", delivery(disabled) == disabled)
    val replaced = disabled.copy(plan = P.Plan(OTHER, due + 30 * HOUR, P.Template.REST, false))
    verify("old generation cannot affect new plan", delivery(replaced, ID, due + 30 * HOUR) == replaced)
    verify("old dismiss cannot affect new plan", P.dismiss(replaced, ID) == replaced)
    val premature = disabled.copy(plan = P.Plan(OTHER, due + 4 * HOUR, P.Template.REST, false))
    verify("daily quota checked at delivery too", delivery(premature, OTHER, due + 4 * HOUR).plan?.reason == P.Miss.RATE_LIMITED)
    verify("rolling 24h retained after disable", P.nextAllowedAt(disabled, due, utc) == due + 24 * HOUR)
    verify("clock rollback retains prior quota", P.nextAllowedAt(disabled, due - 100 * HOUR, utc) == due + 24 * HOUR)
    verify("after 24h quota comes back", P.nextAllowedAt(disabled, due + 24 * HOUR, utc) == null)

    // Same date on a 25h fall-back day remains blocked, even after the rolling 24h.
    // 2026-11-01 00:30 EDT -> 2026-11-01 23:30 EST.
    val fallBack = ZonedDateTime.parse("2026-11-01T00:30:00-04:00[America/New_York]").toInstant().toEpochMilli()
    val midnight = ZonedDateTime.parse("2026-11-02T00:00:00-05:00[America/New_York]").toInstant().toEpochMilli()
    val last = P.State(lastDeliveredAtMs = fallBack)
    verify("25h fallback day quota", P.nextAllowedAt(last, fallBack + 24 * HOUR, ny) == midnight)
    verify("after fall-back midnight eligible", P.nextAllowedAt(last, midnight, ny) == null)
    println("PerlicaLocalReminderPolicy: $checks checks passed (offline JVM).")
}
