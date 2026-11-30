import {useEffect,useRef,useState} from "react";
import {Button} from "@/components/ui/button";
const cents=v=>/^\d{1,6}(\.\d{1,2})?$/.test(v.trim())?Math.round(Number(v)*100):null;
const money=c=>new Intl.NumberFormat("en-ZA",{style:"currency",currency:"ZAR"}).format(c/100);
async function rpc(token,name,body,signal){
 const response=await fetch(import.meta.env.VITE_SUPABASE_URL+"/rest/v1/rpc/"+name,{method:"POST",cache:"no-store",signal,headers:{apikey:import.meta.env.VITE_SUPABASE_ANON_KEY,Authorization:"Bearer "+token,"Content-Type":"application/json"},body:JSON.stringify(body)});
 if(!response.ok)throw Error("Quote request unavailable");
 return response.json();
}
function StockPreparation({token,requestId}){
 const [report,setReport]=useState(null),[loading,setLoading]=useState(true),[error,setError]=useState(false),[refresh,setRefresh]=useState(0);
 useEffect(()=>{
 const controller=new AbortController();setReport(null);setLoading(true);setError(false);
 rpc(token,"admin_get_brands_stock_preparation",{p_request_id:requestId},controller.signal).then(d=>{if(!Array.isArray(d?.rows)||!Array.isArray(d?.blockers))throw Error("Invalid stock preview");if(!controller.signal.aborted)setReport(d);}).catch(()=>{if(!controller.signal.aborted)setError(true);}).finally(()=>{if(!controller.signal.aborted)setLoading(false);});
 return()=>controller.abort();
 },[token,requestId,refresh]);
 const labels={stock_unverified:"Stock count required",stock_count_stale:"Stock count expired",purchase_review:"Purchase review",stock_available:"Stock available — not reserved",reserved:"Requirement reserved"};
 return <section className="rounded-xl border bg-white p-4 space-y-3">
 <div className="flex flex-wrap justify-between gap-2"><div><h4 className="font-semibold">Stock & purchasing preparation</h4><p className="text-xs text-slate-500">Exact inventory variants · read-only</p></div><Button type="button" variant="outline" disabled={loading} onClick={()=>setRefresh(n=>n+1)}>Refresh stock</Button></div>
 {loading?<p role="status" className="text-sm">Checking inventory availability…</p>:error?<p role="alert" className="text-sm text-red-700">Stock preview unavailable.</p>:report&&<>
 <p className="text-sm font-medium">{report.all_reserved?"Existing reservations cover requirement":report.verified_stock_coverage?"Verified stock covers requirement — reservation not confirmed":"Stock review required"}</p>
 {report.blockers.map(code=><p key={code} className="text-xs text-amber-900">{code.replaceAll("_"," ")}</p>)}
 {report.rows.map(r=><div key={r.variant_id} className="rounded-lg border p-3 space-y-2 text-sm"><div className="flex flex-wrap justify-between gap-2"><strong>{r.size} / {r.colour} · {r.required_qty} units</strong><span className="text-xs font-medium">{labels[r.status]||"Review required"}</span></div><p className="text-xs break-all">SKU: {r.sku}</p>
 <div className="grid grid-cols-2 gap-2 text-xs"><p>Available: {r.available_qty??"Unverified"}</p><p>Shortage: {r.shortage_qty??"Unknown"}</p><p>Already reserved for order: {r.own_reserved_qty}</p><p>Count: {r.balance_verified_at?new Date(r.balance_verified_at).toLocaleString("en-ZA"):"Not verified"}</p></div>
 {r.status==="purchase_review"&&<div className="border-t pt-2 space-y-1"><p className="text-xs font-medium">Approved exact supplier mappings (not stock confirmations)</p>{!r.supplier_candidates?.length?<p className="text-xs text-slate-500">No approved exact supplier mapping returned. Source manually.</p>:r.supplier_candidates.map(s=><p key={s.supplier_variant_id} className="text-xs">{s.supplier_name||"Supplier"} · {s.supplier_sku} · {s.unit_cost==null?"Cost unconfirmed":money(Math.round(Number(s.unit_cost)*100))+" / unit"}{s.lead_time_days!=null?" · "+s.lead_time_days+" days recorded":""}</p>)}</div>}
 </div>)}
 <p className="rounded-lg bg-amber-50 p-3 text-xs text-amber-900">Counts must be verified within {report.balance_max_age_hours} hours for this pilot. Availability is not a reservation. Shortages are planning quantities only; supplier availability and prices require confirmation. No purchase order, reservation, stock deduction or release is created here.</p></>}
 </section>;
}

function OrderPreparation({token,requestId}){
 const [report,setReport]=useState(null),[loading,setLoading]=useState(true),[error,setError]=useState(false),[refresh,setRefresh]=useState(0);
 useEffect(()=>{
  const controller=new AbortController();setReport(null);setLoading(true);setError(false);
  rpc(token,"admin_get_brands_order_preparation",{p_request_id:requestId},controller.signal).then(d=>{if(!Array.isArray(d?.blockers)||!Array.isArray(d?.proposed_components))throw Error("Invalid manifest");if(!controller.signal.aborted)setReport(d);}).catch(()=>{if(!controller.signal.aborted)setError(true);}).finally(()=>{if(!controller.signal.aborted)setLoading(false);});
  return()=>controller.abort();
 },[token,requestId,refresh]);
 return <section className="rounded-xl border bg-white p-4 space-y-3">
 <div className="flex flex-wrap justify-between gap-2"><div><h4 className="font-semibold">Order preparation preview</h4><p className="text-xs text-slate-500">Read-only · catalogue blank pilot</p></div><Button type="button" variant="outline" disabled={loading} onClick={()=>setRefresh(n=>n+1)}>Refresh preview</Button></div>
 {loading?<p role="status" className="text-sm">Checking accepted commercial and stock references…</p>:error?<p role="alert" className="text-sm text-red-700">Preparation preview unavailable.</p>:report&&<>
 <p className="text-sm font-medium">{report.preparation_checks_pass?"Preparation checks passed — release held":"Preparation incomplete"}</p>
 {report.invoice_number&&<p className="text-sm">{report.invoice_number} · accepted total {money(Math.round(Number(report.accepted_total)*100))} · {report.ledger_entry_count} existing ledger entries</p>}
 {report.blockers.length>0&&<div className="space-y-1">{report.blockers.map(code=><p key={code} className="text-xs text-amber-900">{code.replaceAll("_"," ")}</p>)}</div>}
 <h5 className="text-sm font-medium">Accepted commercial lines (unchanged)</h5>
 {report.commercial_lines.map((l,i)=><div key={i} className="flex flex-wrap justify-between gap-2 text-sm"><span>{l.item_name} × {l.quantity}</span><span>{money(Math.round(Number(l.item_total)*100))}</span></div>)}
 <h5 className="text-sm font-medium">Proposed operational components</h5>
 {report.proposed_components.length===0?<p className="text-sm text-slate-500">No validated blank components available.</p>:report.proposed_components.map((p,i)=><div key={i} className="rounded-lg border p-3 text-sm"><p className="font-medium">{p.size} / {p.colour} · {p.quantity} units</p><p className="text-xs break-all">SKU: {p.sku} · {p.component_type.replaceAll("_"," ")}</p><p className="text-xs text-slate-500">No artwork required for this blank component.</p></div>)}
 <p className="rounded-lg bg-amber-50 p-3 text-xs text-amber-900">No order, production snapshot, payment or inventory movement has been created. Payment provenance, available stock and final release remain unverified. Commercial lines are not repriced by operational size splits.</p></>}
 </section>;
}

function PreflightPanel({token,requestId}){
 const [report,setReport]=useState(null),[loading,setLoading]=useState(true),[error,setError]=useState(false),[refresh,setRefresh]=useState(0);
 useEffect(()=>{
  const controller=new AbortController();setReport(null);setLoading(true);setError(false);
  rpc(token,"admin_get_brands_manufacturing_preflight",{p_request_id:requestId},controller.signal).then(d=>{if(!Array.isArray(d?.checks))throw Error("Invalid preflight");if(!controller.signal.aborted)setReport(d);}).catch(()=>{if(!controller.signal.aborted)setError(true);}).finally(()=>{if(!controller.signal.aborted)setLoading(false);});
  return()=>controller.abort();
 },[token,requestId,refresh]);
 return <section className="rounded-xl border bg-white p-4 space-y-3"><div className="flex flex-wrap items-center justify-between gap-2"><div><h4 className="font-semibold">Pre-production diagnostics</h4><p className="text-xs text-slate-500">Read-only checks · no order creation</p></div><Button type="button" variant="outline" disabled={loading} onClick={()=>setRefresh(n=>n+1)}>Refresh checks</Button></div>
 {loading?<p role="status" className="text-sm">Checking commercial and manufacturing readiness…</p>:error?<p role="alert" className="text-sm text-red-700">Diagnostic report unavailable.</p>:report&&<><p className="text-sm">Manufacturing route: {String(report.route).replaceAll("_"," ")} · {report.quantity} units</p><p className="text-sm font-medium">{report.financial_checks_pass?"Ledger and invoice scope checks passed":"Financial checks incomplete"}</p><div className="divide-y">{report.checks.map(check=><div className="py-3 flex items-start gap-3" key={check.code}><span className={"shrink-0 rounded border px-2 py-1 text-xs font-medium "+(check.status==="pass"?"text-emerald-700":check.status==="review"?"text-amber-800":"text-red-700")}>{check.status==="pass"?"Passed":check.status==="review"?"Review":"Blocked"}</span><div><p className="text-xs font-semibold">{check.code.replaceAll("_"," ")}</p><p className="text-sm text-slate-600">{check.message}</p></div></div>)}</div><p className="rounded-lg bg-amber-50 p-3 text-xs text-amber-900">Release disabled. Payment provenance, product configuration and order-line snapshots must be independently verified. This report cannot authorise production.</p></>}
 </section>;
}

function InvoiceIntentPanel({token,requestId}){
 const [data,setData]=useState(null),[error,setError]=useState(false),[refresh,setRefresh]=useState(0);
 useEffect(()=>{
 const controller=new AbortController();setData(null);setError(false);
 rpc(token,"admin_get_brands_invoice_intent",{p_request_id:requestId},controller.signal).then(d=>{if(!d||typeof d.checkout_enabled!=="boolean")throw Error("Invalid intent");if(!controller.signal.aborted)setData(d);}).catch(()=>{if(!controller.signal.aborted)setError(true);});
 return()=>controller.abort();
 },[token,requestId,refresh]);
 const intent=data?.intent;
 return <section className="rounded-xl border bg-white p-4 space-y-3"><div className="flex flex-wrap justify-between gap-2"><div><h4 className="font-semibold">Invoice payment intent</h4><p className="text-xs text-slate-500">Sandbox-only preparation · read-only</p></div><Button type="button" variant="outline" onClick={()=>setRefresh(n=>n+1)}>Refresh</Button></div>
 {error?<p role="alert" className="text-sm text-red-700">Intent status unavailable.</p>:!data?<p role="status" className="text-sm text-slate-500">Checking intent…</p>:!intent?<p className="text-sm text-slate-500">No payment intent prepared.</p>:<div className="rounded-lg border p-3 space-y-2 text-sm"><div className="flex justify-between gap-2"><strong>{money(Math.round(Number(intent.amount)*100))} · {intent.currency}</strong><span>{intent.environment}</span></div><p className="break-all text-xs">{intent.reference}</p><p>State: {String(intent.state).replaceAll("_"," ")}</p><p className="text-xs">Expires: {new Date(intent.expires_at).toLocaleString("en-ZA")}</p></div>}
 <p className="rounded-lg bg-amber-50 p-3 text-xs text-amber-900">Checkout disabled. Matching sandbox evidence cannot credit the invoice, confirm a live payment or release an order. Expired or conflicting intents require reconciliation before replacement.</p>
 </section>;
}

function ProviderObservationPanel({token,requestId}){
 const [data,setData]=useState(null),[error,setError]=useState(false),[refresh,setRefresh]=useState(0);
 useEffect(()=>{
 const controller=new AbortController();setData(null);setError(false);
 rpc(token,"admin_get_brands_provider_observations",{p_request_id:requestId},controller.signal).then(d=>{if(!Array.isArray(d?.observations))throw Error("Invalid observations");if(!controller.signal.aborted)setData(d);}).catch(()=>{if(!controller.signal.aborted)setError(true);});
 return()=>controller.abort();
 },[token,requestId,refresh]);
 return <section className="rounded-xl border bg-white p-4 space-y-3"><div className="flex flex-wrap justify-between gap-2"><div><h4 className="font-semibold">PayFast provider observations</h4><p className="text-xs text-slate-500">Callback evidence · not ledger payments</p></div><Button type="button" variant="outline" onClick={()=>setRefresh(n=>n+1)}>Refresh</Button></div>
 {error?<p role="alert" className="text-sm text-red-700">Provider observations unavailable.</p>:!data?<p role="status" className="text-sm text-slate-500">Checking provider evidence…</p>:<>
 {data.observations.length===0?<p className="text-sm text-slate-500">No provider observations recorded.</p>:data.observations.map((o,i)=><div key={i} className="rounded-lg border p-3 text-sm space-y-1"><div className="flex justify-between gap-2"><strong>{money(Math.round(Number(o.amount)*100))}</strong><span className="text-xs font-medium">{o.environment==="sandbox"?"Sandbox / test":"Live endpoint · review required"}</span></div><p className="text-xs break-words">{o.provider_reference} · received {o.occurrence_count} time(s)</p><p className="text-xs">{o.invoice_reference_matches?"Invoice reference matches":"Invoice reference mismatch"}</p>{o.reference_conflict&&<p className="text-xs font-medium text-red-700">Conflicting provider reference — reconcile independently.</p>}</div>)}
 <p className="rounded-lg bg-amber-50 p-3 text-xs text-amber-900">No observation is credited as payment. Online invoice checkout remains held until an environment-bound payment intent is available. Do not request payment based on this evidence.</p></>}
 </section>;
}

function PaymentEvidencePanel({token,requestId}){
 const [data,setData]=useState(null),[error,setError]=useState(""),[refresh,setRefresh]=useState(0),[selected,setSelected]=useState(""),[assessment,setAssessment]=useState(""),[reference,setReference]=useState(""),[note,setNote]=useState(""),[busy,setBusy]=useState(false);
 const pending=useRef(false),alive=useRef(false);
 useEffect(()=>{alive.current=true;return()=>{alive.current=false;};},[]);
 useEffect(()=>{
 const controller=new AbortController();setData(null);setError("");setSelected("");setAssessment("");setReference("");setNote("");
 rpc(token,"admin_get_brands_payment_evidence",{p_request_id:requestId},controller.signal).then(d=>{if(!Array.isArray(d?.payments))throw Error("Invalid evidence response");if(!controller.signal.aborted)setData(d);}).catch(()=>{if(!controller.signal.aborted)setError("Payment evidence unavailable. Refresh to retry.");});
 return()=>controller.abort();
 },[token,requestId,refresh]);
 const payment=data?.payments.find(p=>p.payment_id===selected);
 const adverse=["sandbox","disputed","refunded"];
 const options=[["unverified","Unverified"],["provider_review_required","Provider review required"],["sandbox","Sandbox / test payment"],["disputed","Disputed payment"],["refunded","Refunded payment"],...(payment?.can_review_manual?[["manual_evidence_reviewed","Independent EFT / cash evidence reviewed"]]:[])].filter(([v])=>!adverse.includes(payment?.assessment)||adverse.includes(v));
 const valid=payment&&options.some(([v])=>v===assessment)&&reference.trim().length>=8&&note.trim().length>=10&&!busy;
 async function save(e){
 e.preventDefault();if(!valid||pending.current||!window.confirm("Record a finance evidence assessment? This does not confirm provider settlement, change the ledger or release an order."))return;
 pending.current=true;setBusy(true);setError("");
 try{const r=await rpc(token,"admin_review_brands_payment_evidence",{p_request_id:requestId,p_payment_id:payment.payment_id,p_expected_revision:payment.revision,p_assessment:assessment,p_evidence_reference:reference.trim(),p_note:note.trim()});if(!Array.isArray(r?.payments))throw Error("Unconfirmed");if(alive.current){setData(r);setSelected("");setAssessment("");setReference("");setNote("");}}
 catch{if(alive.current)setError("Assessment not confirmed. Refresh to check the current revision, independent reviewer eligibility and existing adverse findings.");}
 finally{pending.current=false;if(alive.current)setBusy(false);}
 }
 return <section className="rounded-xl border bg-white p-4 space-y-3"><div className="flex flex-wrap justify-between gap-2"><div><h4 className="font-semibold">Payment evidence review</h4><p className="text-xs text-slate-500">Finance only · independent review · no ledger writes</p></div><Button type="button" variant="outline" disabled={busy} onClick={()=>setRefresh(n=>n+1)}>Refresh</Button></div>
 {error&&<p role="alert" className="text-sm text-red-700">{error}</p>}
 {!data?<p className="text-sm text-slate-500">{error?"Unavailable":"Loading evidence status…"}</p>:<>
 <p className="text-sm font-medium">{data.adverse_evidence?"Adverse evidence recorded — separate reconciliation required":data.manual_review_complete?"All recorded manual payments independently reviewed":"Evidence review incomplete"}</p>
 {data.payments.length===0?<p className="text-sm text-slate-500">No recorded invoice payments yet.</p>:data.payments.map(p=><button type="button" disabled={busy} key={p.payment_id} onClick={()=>{setSelected(p.payment_id);setAssessment("");setReference("");setNote("");setError("");}} className={"w-full rounded-lg border p-3 text-left text-sm "+(selected===p.payment_id?"bg-slate-50":"")}><div className="flex justify-between gap-2"><strong>{money(Math.round(Number(p.amount)*100))} · {p.method}</strong><span className="text-xs">{String(p.assessment).replaceAll("_"," ")}</span></div><p className="text-xs break-words mt-1">{p.reference||"No payment reference"} · review {p.revision}</p>{p.evidence_reference&&<p className="text-xs mt-1 break-words">Evidence ref: {p.evidence_reference}</p>}</button>)}
 {payment&&<form onSubmit={save} className="space-y-3 border-t pt-3"><fieldset disabled={busy} className="space-y-3"><label className="block text-sm">Assessment<select required value={assessment} onChange={e=>setAssessment(e.target.value)} className="mt-1 w-full rounded border p-2"><option value="">Choose assessment</option>{options.map(([v,l])=><option key={v} value={v}>{l}</option>)}</select></label>{!payment.can_review_manual&&<p className="text-xs text-slate-500">Positive manual assessment requires an independent reviewer, an EFT/cash ledger entry and an existing payment reference. PayFast requires provider evidence.</p>}<label className="block text-sm">Independent evidence reference<input required maxLength={160} value={reference} onChange={e=>setReference(e.target.value)} className="mt-1 w-full rounded border p-2" placeholder="Bank entry or receipt reference; no account credentials"/></label><label className="block text-sm">What was checked?<textarea required rows={3} maxLength={1000} value={note} onChange={e=>setNote(e.target.value)} className="mt-1 w-full rounded border p-2"/></label></fieldset><Button type="submit" disabled={!valid}>{busy?"Recording…":"Record evidence assessment"}</Button></form>}
 <p className="rounded-lg bg-amber-50 p-3 text-xs text-amber-900">Staff assessment is not automatic proof of live provider settlement. Adverse assessments require separate reconciliation. Payment, order and release states are unchanged.</p></>}
 </section>;
}

const SHARED_FINANCE_LABELS={unpaid:"Payment outstanding",partial_recorded:"Partial payment recorded",settled_recorded:"Settlement recorded — verification pending",manual_evidence_reviewed:"Manual payment evidence reviewed",review_required:"Payment requires reconciliation",unavailable:"Payment status unavailable"};
function PaymentAuthorityPanel({token,requestId}){
 const [data,setData]=useState(null),[diagnostics,setDiagnostics]=useState(null),[error,setError]=useState(false),[refresh,setRefresh]=useState(0);
 useEffect(()=>{
  const controller=new AbortController();setData(null);setDiagnostics(null);setError(false);
  rpc(token,"admin_get_brands_financial_status",{p_request_id:requestId},controller.signal).then(d=>{if(!Object.hasOwn(SHARED_FINANCE_LABELS,d?.financial_state)||d.release_enabled!==false||(d.financial_state!=="unavailable"&&(d.contract_version!==1||d.currency!=="ZAR"||d.provider_live_verified!==false)))throw Error("Invalid projection");if(!controller.signal.aborted)setData(d);}).catch(()=>{if(!controller.signal.aborted)setError(true);});
  rpc(token,"admin_get_brands_order_payment_projection",{p_request_id:requestId},controller.signal).then(d=>{if(!controller.signal.aborted&&d?.payment_route)setDiagnostics(d);}).catch(()=>{});
  return()=>controller.abort();
 },[token,requestId,refresh]);
 return <section className="rounded-xl border bg-white p-4 space-y-3"><div className="flex flex-wrap justify-between gap-2"><div><h4 className="font-semibold">Shared financial status</h4><p className="text-xs text-slate-500">Same invoice authority as Accounts · read-only</p></div><Button type="button" variant="outline" onClick={()=>setRefresh(n=>n+1)}>Refresh</Button></div>
 {error?<p role="alert" className="text-sm text-red-700">Payment projection unavailable.</p>:!data?<p role="status" className="text-sm text-slate-500">Checking invoice ledger…</p>:<>
 <p className="text-sm font-semibold">{SHARED_FINANCE_LABELS[data.financial_state]}</p>
 {data.invoice_id&&[["Invoice total",data.invoice_total],["Recorded payments",data.recorded_amount],["Recorded balance",data.recorded_balance]].map(([label,value])=><div key={label} className="flex justify-between gap-2 text-sm"><span>{label}</span><span>{value==null?"Review required":money(Math.round(Number(value)*100))}</span></div>)}
 {data.sandbox_state==="matched_sandbox"&&<p className="text-xs font-medium">Sandbox test matched — no real payment credited.</p>}
 {data.sandbox_state==="review_required"&&<p className="text-xs font-medium text-amber-900">Sandbox evidence requires reconciliation.</p>}
 {diagnostics&&diagnostics.invoice_id===data.invoice_id?<div className="border-t pt-2 space-y-1"><p className="text-xs">Order relation: {diagnostics.relation_state} · {diagnostics.ledger_entry_count} invoice ledger entries</p><p className="text-xs">Separate retail payments: {diagnostics.retail_payment_count} · Completed order transactions: {diagnostics.completed_transaction_count}</p></div>:<p className="text-xs text-slate-500">Order-link diagnostics unavailable.</p>}
 <p className="rounded-lg bg-amber-50 p-3 text-xs text-amber-900">Live provider settlement is not verified. The invoice remains the only intended payment route. This status does not create an order, post money or release production. Do not request payment again based on a mirror's status.</p></>}
 </section>;
}

function BillingPanel({token,requestId}){
 const [data,setData]=useState(undefined),[error,setError]=useState(""),[refresh,setRefresh]=useState(0),[busy,setBusy]=useState(false);
 const pending=useRef(false),alive=useRef(false);
 useEffect(()=>{alive.current=true;return()=>{alive.current=false;};},[]);
 useEffect(()=>{
  const controller=new AbortController();setData(undefined);setError("");
  rpc(token,"admin_get_brands_manufacturing_billing",{p_request_id:requestId},controller.signal).then(d=>{if(!controller.signal.aborted)setData(d);}).catch(()=>{if(!controller.signal.aborted)setError("Billing status unavailable. Refresh to retry.");});
  return()=>controller.abort();
 },[token,requestId,refresh]);
 async function create(){
  if(pending.current||!data?.accepted_revision_id||data.invoice_id||data.quote_status!=="accepted")return;
  if(!window.confirm("Create the canonical draft invoice from the accepted quotation? No payment or order will be created."))return;
  pending.current=true;setBusy(true);setError("");
  try{const r=await rpc(token,"admin_create_brands_manufacturing_invoice",{p_request_id:requestId,p_expected_revision:data.accepted_revision_id});if(!r?.invoice_id)throw Error("Unconfirmed");if(alive.current)setRefresh(n=>n+1);}
  catch{if(alive.current)setError("Invoice creation not confirmed. Refresh to check the accepted revision and existing invoice.");}
  finally{pending.current=false;if(alive.current)setBusy(false);}
 }
 return <div className="rounded-xl border bg-white p-4 space-y-3"><div className="flex flex-wrap items-center justify-between gap-2"><h4 className="font-semibold">Invoice & payment</h4><Button variant="outline" type="button" disabled={busy} onClick={()=>setRefresh(n=>n+1)}>Refresh billing</Button></div>
 {error&&<p role="alert" className="text-sm text-red-700">{error}</p>}
 {data===undefined?<p className="text-sm text-slate-500">{error?"Billing unavailable.":"Checking accepted quotation…"}</p>:data?.invoice_id?<div className="space-y-2 text-sm"><p className="font-medium">{data.invoice_number} · {data.invoice_status}</p>{[["Invoice total",data.total],["Ledger payments",data.amount_paid],["Outstanding balance",data.balance_due]].map(([label,value])=><div key={label} className="flex justify-between gap-2"><span>{label}</span><span>{money(Math.round(Number(value)*100))}</span></div>)}<p>Payment: {data.payment_status}</p><p className="text-xs text-slate-500 break-all">Invoice ID: {data.invoice_id}</p><p className="text-xs text-slate-500">Use the existing OPPS Invoices workspace to review, issue and reconcile payments.</p></div>:data?.quote_status==="accepted"&&data.accepted_revision_id?<Button type="button" disabled={busy} onClick={create}>{busy?"Creating…":"Create OPPS draft invoice"}</Button>:<p className="text-sm text-slate-500">Await an accepted quotation before invoicing.</p>}
 <p className="rounded-lg bg-amber-50 p-3 text-xs text-amber-900">Production release remains disabled for this manufacturing bridge, even when the payment ledger is settled.</p></div>;
}

export default function BrandsManufacturingQuote({token,request}){
 const [state,setState]=useState("loading"),[quote,setQuote]=useState(null),[refresh,setRefresh]=useState(0),[error,setError]=useState("");
 const [unit,setUnit]=useState(""),[setup,setSetup]=useState("0"),[sample,setSample]=useState("0"),[shipping,setShipping]=useState("0"),[tax,setTax]=useState(""),[validUntil,setValidUntil]=useState(""),[terms,setTerms]=useState("");
 const [cost,setCost]=useState(""),[retail,setRetail]=useState("");
 const [confirmed,setConfirmed]=useState(false),[saving,setSaving]=useState(false);
 const pending=useRef(false),alive=useRef(false);
 useEffect(()=>{alive.current=true;return()=>{alive.current=false;};},[]);
 useEffect(()=>{
 const controller=new AbortController();setState("loading");setQuote(null);
 rpc(token,"admin_get_brands_manufacturing_quote",{p_request_id:request.id},controller.signal).then(data=>{if(!controller.signal.aborted){setQuote(data);setState("ready");}}).catch(()=>{if(!controller.signal.aborted)setState("error");});
 return()=>controller.abort();
 },[token,request.id,refresh]);
 const values=[unit,setup,sample,shipping,tax].map(cents),[u,a,b,s,t]=values;
 const amounts=values.every(v=>v!==null&&v>=0)&&u>0&&values.slice(0,4).every(v=>v<=10000000)&&t<=10000;
 const subtotal=amounts?u*request.quantity+a+b+s:0;
 const total=amounts?subtotal+[u*request.quantity,a,b,s].reduce((n,line)=>n+Math.round(line*t/10000),0):0;
 const cc=cents(cost),rr=cents(retail);
 const valid=state==="ready"&&!quote&&request.status==="reviewing"&&amounts&&validUntil&&terms.trim()&&confirmed&&!saving;
 async function submit(e){
 e.preventDefault();if(!valid||pending.current)return;
 if(!window.confirm("Create one unpublished OPPS draft quotation? No invoice, payment request or order will be created."))return;
 pending.current=true;setSaving(true);setError("");
 try{
 const result=await rpc(token,"admin_create_brands_manufacturing_quote",{p_request_id:request.id,p_expected_updated_at:request.updated_at,p_unit_cents:u,p_setup_cents:a,p_sample_cents:b,p_shipping_cents:s,p_tax_basis_points:t,p_valid_until:validUntil,p_terms:terms.trim()});
 if(!result?.quote_id)throw Error("Unconfirmed");
 if(alive.current)setRefresh(n=>n+1);
 }catch{if(alive.current)setError("Creation not confirmed. Refresh the quote status before retrying; the server prevents duplicate quotations.");}
 finally{pending.current=false;if(alive.current)setSaving(false);}
 }
 return <section className="rounded-xl border border-violet-200 bg-violet-50/40 p-4 space-y-4">
 <header className="flex flex-wrap items-center justify-between gap-2"><div><p className="text-xs uppercase tracking-wider text-slate-500">Finance / OPPS quotations</p><h3 className="font-semibold mt-1">Manufacturing quotation</h3></div><Button type="button" variant="outline" disabled={saving} onClick={()=>setRefresh(n=>n+1)}>Refresh quote status</Button></header>
 {state==="loading"?<p role="status" className="text-sm">Checking quote link…</p>:state==="error"?<p role="alert" className="text-sm text-slate-600">Quotation access unavailable. Authorised finance staff only.</p>:quote?<div className="rounded-lg bg-white border p-3"><p className="font-medium">{quote.quote_number} · {quote.status}</p><p className="text-sm mt-1">{money(Math.round(Number(quote.total)*100))}</p><p className="text-xs mt-2 break-all">Quote ID: {quote.quote_id}</p><p className="text-xs mt-2 text-slate-500">Continue in the existing OPPS quotations workspace. This enquiry cannot create a second quote.</p></div>:request.status!=="reviewing"?<p className="text-sm">Mark this enquiry reviewing before creating its draft quotation.</p>:<form onSubmit={submit} className="space-y-3">
 <p className="text-sm">Quantity: {request.quantity}. Enter staff-confirmed selling rates in ZAR, before tax.</p>
 <fieldset disabled={saving} className="grid gap-3 sm:grid-cols-2">{[["Unit manufacturing rate",unit,setUnit],["Once-off setup",setup,setSetup],["Sampling fee",sample,setSample],["Shipping",shipping,setShipping],["Tax percentage (explicit)",tax,setTax]].map(([label,value,setter])=><label key={label} className="text-sm font-medium">{label}<input required type="text" inputMode="decimal" value={value} onChange={e=>{setter(e.target.value);setConfirmed(false);}} className="mt-1 w-full rounded-lg border p-2"/></label>)}<label className="text-sm font-medium">Valid until<input type="date" required value={validUntil} onChange={e=>setValidUntil(e.target.value)} className="mt-1 w-full rounded-lg border p-2"/></label></fieldset>
 <label className="block text-sm font-medium">Quotation terms and scope<textarea required maxLength={1500} rows={4} value={terms} disabled={saving} onChange={e=>{setTerms(e.target.value);setConfirmed(false);}} placeholder="Confirm garment, decoration, size split, pricing basis and lead time." className="mt-1 w-full rounded-lg border p-3"/></label>
 <div className="rounded-lg bg-white border p-3"><p className="text-xs text-slate-500">Estimated draft totals</p><p className="text-sm mt-2">Subtotal: {amounts?money(subtotal):"Enter rates and tax"}</p><p className="text-lg font-semibold">{amounts?money(total):"—"}</p></div>
 <div className="rounded-lg bg-white border p-3 space-y-2"><p className="text-sm font-medium">Internal planning calculator (not saved or sent)</p><div className="grid gap-2 sm:grid-cols-2"><label className="text-xs">Joint X estimated cost/unit<input value={cost} onChange={e=>setCost(e.target.value)} inputMode="decimal" className="mt-1 w-full rounded border p-2"/></label><label className="text-xs">Merchant intended retail/unit (before tax)<input value={retail} onChange={e=>setRetail(e.target.value)} inputMode="decimal" className="mt-1 w-full rounded border p-2"/></label></div>{amounts&&cc!==null&&<p className="text-xs">Joint X estimated unit gross profit: {money(u-cc)} · {((u-cc)/u*100).toFixed(1)}%</p>}{amounts&&rr!==null&&rr>0&&<p className="text-xs">Merchant estimated unit gross profit: {money(rr-u)} · {((rr-u)/rr*100).toFixed(1)}%</p>}<p className="text-xs text-slate-500">Unit-only estimates before setup, sampling, shipping, payment fees and tax.</p></div>
 <label className="flex gap-2 text-sm"><input type="checkbox" checked={confirmed} disabled={saving} onChange={e=>setConfirmed(e.target.checked)}/>I have reviewed current specifications, options, availability and commercial rates. This is a draft only.</label>
 <Button type="submit" disabled={!valid}>{saving?"Creating…":"Create OPPS draft quotation"}</Button>
 </form>}
 {quote&&state==="ready"&&<BillingPanel token={token} requestId={request.id}/>}
 {quote&&state==="ready"&&<PaymentAuthorityPanel token={token} requestId={request.id}/>}
 {quote&&state==="ready"&&<PaymentEvidencePanel token={token} requestId={request.id}/>}
 {quote&&state==="ready"&&<ProviderObservationPanel token={token} requestId={request.id}/>}
 {quote&&state==="ready"&&<InvoiceIntentPanel token={token} requestId={request.id}/>}
 {quote&&state==="ready"&&<PreflightPanel token={token} requestId={request.id}/>}
 {quote&&state==="ready"&&<OrderPreparation token={token} requestId={request.id}/>}
 {quote&&state==="ready"&&<StockPreparation token={token} requestId={request.id}/>}
 {error&&<p role="alert" className="text-sm text-red-700">{error}</p>}
 </section>;
}
