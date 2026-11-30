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

// Evidence-based display; never infer downstream completion from upstream readiness.
export function buildManufacturingTimeline(row,data) {
 const obj=v=>v&&typeof v==="object"&&!Array.isArray(v)?v:null;
 const id=v=>typeof v==="string"&&v.trim()?v:null;
 const p=obj(data?.preparation),b=obj(data?.billing),f=obj(data?.payment),e=obj(data?.evidence),s=obj(data?.stock);
 const loaded=data!=null&&Object.hasOwn(data,"billing")&&(data.billing===null||b!==null);
 const quote=id(b?.quote_id),invoice=id(b?.invoice_id),order=id(f?.order_id);
 const inconsistent=Boolean((loaded&&p&&id(p.quote_id)!==quote)||(loaded&&f&&id(f.invoice_id)!==invoice)||(f&&e&&id(f.invoice_id)!==id(e.invoice_id))||(loaded&&p&&id(p.invoice_id)&&id(p.invoice_id)!==invoice)||(f&&s&&id(s.order_id)&&id(s.order_id)!==order)||(b&&p&&id(p.accepted_revision_id)&&id(p.accepted_revision_id)!==id(b.accepted_revision_id)));
 const stages=[];
 const add=(key,title,state,detail,reference=null)=>stages.push({key,title,state,detail,reference});
 const label=v=>String(v??"unknown").replaceAll("_"," ");
 add("request","Customer enquiry",id(row?.id)?"confirmed":"unavailable",id(row?.id)?`Enquiry status: ${label(row.status)}.`:"Enquiry record unavailable.",id(row?.id));
 if(!loaded)add("quote","Quotation & acceptance","unavailable","Canonical quote report unavailable.");
 else if(inconsistent)add("quote","Quotation & acceptance","review","Reports disagree; refresh to reconcile linked records.");
 else if(!quote)add("quote","Quotation & acceptance","pending","No linked quotation reported.");
 else if(["accepted","converted"].includes(b.quote_status)&&id(b.accepted_revision_id))add("quote","Quotation & acceptance","confirmed",`Accepted revision ${b.accepted_revision_id}.`,b.quote_number||quote);
 else add("quote","Quotation & acceptance","review",`Quote status: ${label(b.quote_status)}. Acceptance not confirmed.`,b.quote_number||quote);
 if(!loaded)add("invoice","Invoice","unavailable","Canonical billing report unavailable.");
 else if(inconsistent)add("invoice","Invoice","review","Invoice references require reconciliation.");
 else if(!invoice)add("invoice","Invoice","pending","No linked invoice reported.");
 else add("invoice","Invoice",["draft","void"].includes(b.invoice_status)||!b.invoice_status?"review":"confirmed",`Invoice recorded; status: ${label(b.invoice_status)}. Not proof of payment.`,b.invoice_number||invoice);
 if(!f||!e||!loaded)add("payment","Financial evidence","unavailable","Payment or evidence report unavailable.");
 else if(inconsistent||e.adverse_evidence===true||f.relation_state==="review")add("payment","Financial evidence","review","Payment evidence or document links require review.");
 else if(!invoice)add("payment","Financial evidence","pending","Awaiting an invoice.");
 else if(f.ledger_state==="settled_recorded"&&e.manual_review_complete===true&&e.adverse_evidence===false)add("payment","Financial evidence","confirmed","Manual evidence reviewed; live provider settlement is not verified.");
 else add("payment","Financial evidence","review",`Ledger: ${label(f.ledger_state)}. Financial clearance not confirmed.`);
 if(!f||!loaded)add("order","OPPS order","unavailable","Order relation report unavailable.");
 else if(inconsistent||f.relation_state==="review"||(f.relation_state==="linked"&&!order))add("order","OPPS order","review","Order linkage requires reconciliation.");
 else if(f.relation_state==="linked"&&order)add("order","OPPS order","confirmed","Canonical invoice/order link reported. Operational status is not inferred.",order);
 else add("order","OPPS order","pending","No verified order link. Activation is disabled in this preview.");
 const rows=Array.isArray(s?.rows)?s.rows:[];
 if(!s)add("materials","Material assessment","unavailable","Stock preparation report unavailable.");
 else if(inconsistent||(Array.isArray(s.blockers)&&s.blockers.length))add("materials","Material assessment","review","Stock or specification blockers require review.");
 else if(rows.some(r=>r?.status==="purchase_review"&&Number.isFinite(r.shortage_qty)&&r.shortage_qty>0))add("materials","Material assessment","review","Verified shortage reported; purchase review required.");
 else if(s.verified_stock_coverage===true&&rows.length&&rows.every(r=>["stock_available","reserved"].includes(r?.status)))add("materials","Material assessment","confirmed","Stock coverage reported at assessment; not production release.");
 else add("materials","Material assessment","review","Stock coverage not verified. Unknown is not zero.");
 add("purchase","Purchasing & receiving","not_connected","Purchase-order and receiving lifecycle read model not connected.");
 if(s&&f&&!inconsistent&&f.relation_state==="linked"&&order&&id(s.order_id)===order&&s.all_reserved===true&&rows.length&&rows.every(r=>r?.status==="reserved"&&Number.isFinite(r.required_qty)&&r.required_qty>0&&r.own_reserved_qty===r.required_qty)&&Array.isArray(s.blockers)&&!s.blockers.length)add("allocation","Stock allocation","confirmed","Exact reserved quantities reported. No picking or consumption inferred.",order);
 else add("allocation","Stock allocation",s?"review":"unavailable",s?"Complete order-specific reservations not confirmed.":"Reservation report unavailable.");
 add("production","Production & picking","not_connected","No deployed manufacturing execution history.");
 add("quality","Quality & packing","not_connected","Inspection and packing records are not connected.");
 add("fulfilment","Dispatch & delivery","not_connected","No verified manufacturing fulfilment history.");
 return {stages,inconsistent,actionsEnabled:false};
}
