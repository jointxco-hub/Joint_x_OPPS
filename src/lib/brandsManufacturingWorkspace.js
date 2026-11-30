// Pure display derivation. Never grants operational authority; server remains authoritative.
export function summarizeManufacturing(row, data) {
  const obj = (value) => value && typeof value === "object" && !Array.isArray(value) ? value : null;
  const list = (value) => Array.isArray(value) ? value : [];
  const prep = obj(data?.preparation), payment = obj(data?.payment), evidence = obj(data?.evidence), stock = obj(data?.stock);
  const linked = payment?.relation_state === "linked" && typeof payment.order_id === "string" && payment.order_id.length > 0;
  const adverse = evidence?.adverse_evidence === true;
  const manual = payment?.ledger_state === "settled_recorded" && evidence?.manual_review_complete === true && !adverse;
  const blockers = [...new Set([...list(prep?.blockers), ...list(stock?.blockers)].filter(x => typeof x === "string"))];
  const rows = list(stock?.rows);
  const knownShortage = rows.some(x => x?.status === "purchase_review" && Number.isFinite(x.shortage_qty) && x.shortage_qty > 0);
  const verifiedCoverage = stock?.verified_stock_coverage === true && rows.length > 0 && rows.every(x => ["stock_available", "reserved"].includes(x?.status));
  let next = "Review enquiry";
  if (row?.status === "closed") next = "Closed enquiry";
  else if (!prep || !payment || !evidence || !stock) next = "Readiness unavailable";
  else if (payment.relation_state === "review" || adverse) next = "Financial or link review";
  else if (linked) next = "Linked order — lifecycle not connected";
  else if (!prep.quote_id) next = "Quotation required";
  else if (!prep.accepted_revision_id) next = "Accepted revision required";
  else if (!payment.invoice_id) next = "Invoice required";
  else if (!manual) next = "Payment evidence review";
  else if (prep.preparation_checks_pass !== true) next = "Preparation review";
  else if (knownShortage) next = "Material shortage";
  else if (!verifiedCoverage) next = "Stock verification required";
  else next = "Preparation checks passed — activation disabled";
  return { next, linked, adverse, manual, blockers, rows, knownShortage, verifiedCoverage, actionsEnabled: false };
}
