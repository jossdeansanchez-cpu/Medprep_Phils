import "server-only";
import { createAdminClient } from "@/lib/supabase/admin";
import { retrievePaymentIntent, type PMPaymentIntent } from "@/lib/billing/paymongo";
import { sendEmail, emailLayout, getUserEmail } from "@/lib/email";
import { BILLING_PERIOD_DAYS, type PlanTier } from "@/lib/billing/plans";
import { coerceTrack } from "@/lib/tracks";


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
    // One call, one transaction. The claim and the extension have to commit or
    // roll back together: committing the claim first — as an earlier version of
    // this did — meant a failed extension left the ledger saying "applied"
    // while the student had no access, and every retry then reported success.
    //
    // Both ids go in. The intent is the unit of purchase, but which id is
    // available depends on when we look: a webhook can arrive before PayMongo
    // attaches the payment. Keying on whichever one happened to exist let the
    // same intent be claimed twice under two different keys, which is the bug
    // the ledger exists to prevent. The function treats a collision on either
    // as already fulfilled.
    const { error } = await db.rpc("apply_payment_fulfillment", {
      p_intent_id: intentId,
      p_payment_id: latestPayment?.id ?? null,
      p_user_id: userId,
      p_plan: plan,
      p_track: track,
      p_period_days: BILLING_PERIOD_DAYS,
    });

    // Never swallow this. A student has been charged; if we cannot record it we
    // must not tell PayMongo we are done. Throwing returns a non-2xx, PayMongo
    // retries, and the whole transaction runs again from a clean state.
    if (error) {
      throw new Error(`Fulfilment failed for intent ${intentId}: ${error.message}`);
    }

    // `applied` false means someone else got there first — still paid, and the
    // period is already correct, so there is nothing to add.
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
