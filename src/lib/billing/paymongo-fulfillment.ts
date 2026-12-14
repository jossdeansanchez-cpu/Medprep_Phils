import "server-only";
import { createAdminClient } from "@/lib/supabase/admin";
import { retrievePaymentIntent, type PMPaymentIntent } from "@/lib/billing/paymongo";
import { sendEmail, emailLayout, getUserEmail } from "@/lib/email";
import { BILLING_INTERVAL, BILLING_PERIOD_DAYS, type PlanTier } from "@/lib/billing/plans";
import { coerceTrack } from "@/lib/tracks";

const DAY = 24 * 60 * 60 * 1000;

/**
 * Apply a Payment Intent's result to the student's subscription row.
 *
 * Called from three places — the PayMongo webhook (primary),
 * /api/paymongo/confirm-intent, and the account page on return from checkout —
 * and PayMongo retries the webhook on any non-2xx, so the same payment arrives
 * here several times as a matter of course.
 *
 * It used to claim that was safe "since it re-derives state from PayMongo each
 * time". Only the *intent* was re-derived; the new expiry came from the
 * subscription row, so every repeat call stacked another year on the last one.
 * 45 of 86 paying students ended up with two years for one year's payment.
 *
 * Idempotency now comes from a claim on public.billing_fulfillments, whose
 * primary key is the payment id. A "have we applied this?" read would not do:
 * the webhook and the return page routinely arrive together and would both read
 * "no" before either wrote. The insert decides it atomically — one caller wins
 * and extends, the rest see the conflict and return the same answer without
 * touching the period.
 */
export async function applyPaymentIntentResult(intentId: string): Promise<{
  status: "paid" | "pending" | "failed";
  plan?: PlanTier;
}> {
  const intent = await retrievePaymentIntent(intentId);
  const metadata = intent.attributes.metadata ?? {};
  const userId = metadata.user_id;
  const plan = metadata.plan as PlanTier | undefined;
  if (!userId || !plan) return { status: "pending" };

  // Which track this payment bought. Intents created before tracks existed carry
  // no value, and those were all PLE — which is what coerceTrack falls back to.
  const track = coerceTrack(metadata.track);

  const succeeded = intent.attributes.status === "succeeded";
  const latestPayment = intent.attributes.payments.at(-1);

  const db = createAdminClient();

  if (succeeded) {
    // The payment, not the intent, is the unit of money: an intent that was
    // retried after a failure carries several payments and only the successful
    // one may buy time. Fall back to the intent id when PayMongo has not
    // attached a payment yet, so a replay still collides with itself.
    const paymentKey = latestPayment?.id ?? intentId;

    const { error: claimError } = await db.from("billing_fulfillments").insert({
      payment_id: paymentKey,
      user_id: userId,
      intent_id: intentId,
      plan,
      track,
    });

    if (claimError) {
      // 23505 — someone else already applied this payment. The student is paid
      // up either way, so report success and leave the period alone.
      if (claimError.code === "23505") return { status: "paid", plan };
      // Anything else means we cannot prove this payment is unapplied. Refusing
      // to extend risks a student paying and waiting; extending risks giving
      // the year away twice, which is the bug this exists to stop. Fail loudly
      // instead: the webhook returns non-2xx, PayMongo retries, and a human
      // sees it.
      throw new Error(`Could not claim payment ${paymentKey}: ${claimError.message}`);
    }

    const { data: existing } = await db
      .from("subscriptions")
      .select("current_period_end, track")
      .eq("user_id", userId)
      .maybeSingle();

    // Paying again while still active extends from the existing end date, so a
    // student never loses time they already paid for. That only holds within one
    // track: a student switching from NMAT to PLE is buying access they did not
    // have, so their remaining NMAT time must not roll over into it.
    const sameTrack = coerceTrack(existing?.track) === track;
    const base =
      sameTrack && existing?.current_period_end
        ? Math.max(new Date(existing.current_period_end).getTime(), Date.now())
        : Date.now();
    const newPeriodEnd = new Date(base + BILLING_PERIOD_DAYS * DAY).toISOString();

    await db.from("subscriptions").upsert({
      user_id: userId,
      plan,
      track,
      interval: BILLING_INTERVAL,
      status: "active",
      paymongo_last_payment_id: latestPayment?.id ?? intentId,
      current_period_end: newPeriodEnd,
      updated_at: new Date().toISOString(),
    });
    return { status: "paid", plan };
  }

  if (intent.attributes.status === "awaiting_payment_method") {
    // Payment failed and PayMongo reset the intent for another attempt.
    const email = await getUserEmail(userId);
    if (email) {
      const site = process.env.NEXT_PUBLIC_SITE_URL || "https://medprep-teal.vercel.app";
      await sendEmail({
        to: email,
        subject: "⚠️ Your MEDprep payment didn't go through",
        html: emailLayout({
          heading: "Payment failed",
          body: "Your last payment attempt for MEDprep didn't complete. No charge was made — you can try again anytime.",
          cta: { label: "Try again", href: `${site}/pricing` },
        }),
      });
    }
    return { status: "failed" };
  }

  return { status: "pending" };
}

export type { PMPaymentIntent };
