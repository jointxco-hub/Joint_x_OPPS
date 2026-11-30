import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

import {
  matchGatewayCheckoutProfile
} from '../supabase/functions/_shared/payfastGatewayProfile.js';

import {
  resolveVerifiedPayfastEnvironment
} from '../supabase/functions/_shared/qrGatewayEnvironmentContract.js';

const source = readFileSync(new URL(
  '../supabase/functions/quick-solution-qr-opps106-live-notify/index.ts',
  import.meta.url
), 'utf8');

const start = source.indexOf(
  '  const { data: bound, error: boundError }'
);

const end = source.lastIndexOf('\n})');

assert.ok(start >= 0 && end > start);

const AsyncFunction = Object.getPrototypeOf(
  async function () {}
).constructor;

// Execute the actual handler routing section.
// No duplicated routing implementation.
const route = new AsyncFunction(
  'supabase',
  'p',
  'amountCents',
  'merchantId',
  'profile',
  'matchGatewayCheckoutProfile',
  'resolveVerifiedPayfastEnvironment',
  'response',
  'console',
  source.slice(start, end)
);

const names = {
  identity: 'qs_opps106_get_counter_qr_checkout_identity',
  quarantine: 'qs_opps106_quarantine_verified_qr_capture',
  review: 'qs_opps106_record_noncomplete_review',
  close: 'qs_opps106_record_counter_qr_noncomplete_live_candidate',
  settle: 'qs_opps106_settle_counter_qr_live_candidate'
};

const merchantId = '123456789';

const requestId = '00000000-0000-4000-8000-000000000941';
const orderId = '00000000-0000-4000-8000-000000000041';
const tenantId = 'a13674aa-0d62-499e-830d-a54079040026';

const profile = {
  ok: true,
  environment: 'live',
  merchantId,
  evidence: 'payfast_itn_validated_live'
};

async function simulate({
  status = 'COMPLETE',
  amount = 6000,
  bound = {},
  identityError = null,
  destinationError = null,
  destinationResult = null
} = {}) {
  const calls = [];

  const p = {
    payment_status: status,
    merchant_id: merchantId,
    custom_str1: orderId,
    custom_str2: 'jointx_qr_v1',
    custom_str3: requestId,
    custom_str4: 'cafe_order',
    custom_str5: tenantId,
    m_payment_id: 'JXQR-' + requestId,
    pf_payment_id: 'OPPS106-RC3-SYNTHETIC'
  };

  const identity = {
    ok: true,
    environment: 'live',
    merchantId,
    requestId,
    orderId,
    tenantId,
    gatewayReference: p.m_payment_id,
    amountCents: 6000,
    ...bound
  };

  const supabase = {
    async rpc(name, args) {
      calls.push({ name, args });

      if (name === names.identity) {
        return {
          data: identityError ? null : identity,
          error: identityError
        };
      }

      assert.ok(Object.values(names).includes(name));

      return {
        data: destinationResult ?? {
          ok: true,
          status:
            name === names.settle ? 'settled' :
            name === names.close ? 'closed' :
            'review_required'
        },
        error: destinationError
      };
    }
  };

  const result = await route(
    supabase,
    p,
    amount,
    merchantId,
    profile,
    matchGatewayCheckoutProfile,
    resolveVerifiedPayfastEnvironment,
    status => ({ status }),
    { error() {}, warn() {} }
  );

  return { result, calls };
}

function check(result, status, expectedCalls) {
  assert.equal(result.result.status, status);
  assert.deepEqual(
    result.calls.map(c => c.name),
    expectedCalls
  );
}

test('RC3-A1: Correct capture settles', async () => {
  const r = await simulate();
  check(r, 200, [names.identity, names.settle]);
  assert.equal(r.calls[1].args.p_amount_cents, 6000);
});

test('RC3-A2: Underpayment goes to Finance review', async () => {
  const r = await simulate({ amount: 5900 });
  check(r, 200, [names.identity, names.quarantine]);
  assert.equal(
    r.calls[1].args.p_reason,
    'CAPTURE_REQUIRES_RECONCILIATION'
  );
});

test('RC3-A3: Overpayment goes to Finance review', async () => {
  const r = await simulate({ amount: 6100 });
  check(r, 200, [names.identity, names.quarantine]);
  assert.equal(
    r.calls[1].args.p_reason,
    'CAPTURE_REQUIRES_RECONCILIATION'
  );
});

test('RC3-A4: Identity database outage is retryable', async () => {
  const r = await simulate({
    identityError: { code: 'TEST_OUTAGE' }
  });
  check(r, 503, [names.identity]);
});

test('RC3-A5: Missing provenance cannot settle', async () => {
  const r = await simulate({
    bound: {
      ok: false,
      reason: 'PROVENANCE_REVIEW_REQUIRED'
    }
  });
  check(r, 200, [names.identity, names.quarantine]);
  assert.equal(
    r.calls[1].args.p_reason,
    'QR_CHECKOUT_PROVENANCE_REVIEW'
  );
});

test('RC3-A6: Sandbox identity cannot settle live', async () => {
  const r = await simulate({
    bound: { environment: 'sandbox' }
  });
  check(r, 200, [names.identity, names.quarantine]);
});

test('RC3-A7: Matching failed event closes intent', async () => {
  const r = await simulate({ status: 'FAILED' });
  check(r, 200, [names.identity, names.close]);
  assert.equal(r.calls[1].args.p_status, 'failed');
});

test('RC3-A8: Matching cancelled event closes intent', async () => {
  const r = await simulate({ status: 'CANCELLED' });
  check(r, 200, [names.identity, names.close]);
  assert.equal(r.calls[1].args.p_status, 'cancelled');
});

test('RC3-A9: Mismatched failed event is record-only', async () => {
  const r = await simulate({
    status: 'FAILED',
    bound: { merchantId: '999999999' }
  });
  check(r, 200, [names.identity, names.review]);
  assert.equal(r.calls[1].args.p_status, 'failed');
});

test('RC3-A10: Cancelled amount mismatch is record-only', async () => {
  const r = await simulate({
    status: 'CANCELLED',
    amount: 5900
  });
  check(r, 200, [names.identity, names.review]);
  assert.equal(r.calls[1].args.p_status, 'cancelled');
});

test('RC3-A11: Settlement database failure is retryable', async () => {
  const r = await simulate({
    destinationError: { code: 'TEST_OUTAGE' }
  });
  check(r, 503, [names.identity, names.settle]);
});

test('RC3-A12: Quarantine failure is not acknowledged', async () => {
  const r = await simulate({
    amount: 5900,
    destinationError: { code: 'TEST_OUTAGE' }
  });
  check(r, 503, [names.identity, names.quarantine]);
});

test('RC3-A13: Conflicting capture remains unresolved', async () => {
  const r = await simulate({
    amount: 6100,
    destinationResult: {
      ok: false,
      reason: 'CAPTURE_REPLAY_CONFLICT'
    }
  });
  check(r, 503, [names.identity, names.quarantine]);
});

test('RC3-A14: Noncomplete review failure is retryable', async () => {
  const r = await simulate({
    status: 'FAILED',
    amount: 5900,
    destinationResult: {
      ok: false,
      reason: 'NONCOMPLETE_REPLAY_CONFLICT'
    }
  });
  check(r, 503, [names.identity, names.review]);
});

test('RC3-A15: Canonical settlement replay acknowledged', async () => {
  const r = await simulate({
    destinationResult: {
      ok: true,
      status: 'replayed'
    }
  });
  check(r, 200, [names.identity, names.settle]);
});

test('RC3-A16: Unexpected identity response fails closed', async () => {
  const r = await simulate({
    bound: {
      ok: false,
      reason: 'UNEXPECTED_RESPONSE'
    }
  });
  check(r, 503, [names.identity]);
});