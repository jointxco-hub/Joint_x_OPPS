import { useEffect, useMemo, useState } from "react";
import { Link } from "react-router-dom";
import BrandsPurchaseRequirement from "@/components/purchaseorders/BrandsPurchaseRequirement";
import BrandsProductionWorkspace from "@/components/managedClients/BrandsProductionWorkspace";
import BrandsFulfilmentWorkspace from "@/components/managedClients/BrandsFulfilmentWorkspace";
import { RefreshCw, Search, LockKeyhole, AlertCircle, ArrowLeft, Boxes, CheckCircle2, Circle, Clock3 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { supabase } from "@/lib/supabaseClient";
import { useWorkspace } from "@/lib/WorkspaceContext";
import { summarizeManufacturing, buildManufacturingTimeline } from "@/lib/brandsManufacturingWorkspace";

export const BRANDS_WORKSPACE_PREVIEW = import.meta.env.VITE_SUPABASE_URL === "https://tijiamrfnxrbitafiflj.supabase.co" && import.meta.env.VITE_BRANDS_SANDBOX === "true";
const rpcNames = {
  billing: "admin_get_brands_manufacturing_billing",
  preparation: "admin_get_brands_order_preparation",
  payment: "admin_get_brands_order_payment_projection",
  evidence: "admin_get_brands_payment_evidence",
  stock: "admin_get_brands_stock_preparation",
};
const productionRpcs = {configuration:"admin_get_brands_manufacturing_configuration",mapping:"admin_get_brands_inventory_mapping"};
const label = value => String(value ?? "Not available").replaceAll("_", " ");
const money = value => typeof value === "number" && Number.isFinite(value) ? new Intl.NumberFormat("en-ZA", {style:"currency",currency:"ZAR"}).format(value) : "Not available";
const qty = value => typeof value === "number" && Number.isFinite(value) ? String(value) : "—";
const date = value => value ? String(value).slice(0, 10) : "Not specified";
const text = value => typeof value === "string" && value.trim() ? value : "Not specified";
async function readRpc(token, name, args, signal) {
  if (!BRANDS_WORKSPACE_PREVIEW || !token || (name !== "admin_list_brands_manufacturing_requests" && ![...Object.values(rpcNames),...Object.values(productionRpcs)].includes(name))) throw Error("Read unavailable");
  const response = await fetch(import.meta.env.VITE_SUPABASE_URL + "/rest/v1/rpc/" + name, {
    method: "POST", cache: "no-store", signal,
    headers: { apikey: import.meta.env.VITE_SUPABASE_ANON_KEY, Authorization: "Bearer " + token, "Content-Type": "application/json" },
    body: JSON.stringify(args),
  });
  if (!response.ok) throw Error(response.status === 403 || response.status === 401 ? "Access denied" : "Read unavailable");
  return response.json();
}
function Panel({title, children}) {
  return <section className="rounded-2xl border border-slate-200 bg-white p-4 md:p-5 space-y-3"><h3 className="font-semibold text-slate-900">{title}</h3>{children}</section>;
}
function Field({name, value}) {
  return <div className="flex flex-wrap items-start justify-between gap-2 text-sm"><span className="text-slate-500">{name}</span><span className="font-medium text-slate-900 break-all text-right">{value ?? "Not available"}</span></div>;
}
function Notice({children}) {
  return <div role="status" className="flex items-start gap-2 rounded-xl bg-amber-50 p-3 text-sm text-amber-900"><AlertCircle className="mt-0.5 h-4 w-4 shrink-0"/><span>{children}</span></div>;
}
export default function BrandsManufacturingWorkspace({onBack,mode="manufacturing",initialRequestId=null}) {
  const {currentWorkspace} = useWorkspace();
  // Client-side preview and tenant selection only; the existing RPCs independently enforce reviewer/finance access.
  if (!BRANDS_WORKSPACE_PREVIEW || currentWorkspace?.slug !== "joint-x") return <div className="p-6"><Button variant="outline" onClick={onBack}>Back to managed clients</Button><p className="mt-4 text-sm">Manufacturing preview is unavailable in this workspace.</p></div>;
  return <SessionWorkspace key={currentWorkspace.tenantId+":"+mode+":"+(initialRequestId||"")} onBack={onBack} mode={mode} initialRequestId={initialRequestId} tenantId={currentWorkspace.tenantId}/>;
}
function SessionWorkspace({onBack,mode,initialRequestId,tenantId}) {
  const [session,setSession] = useState(undefined);
  useEffect(()=>{
    if(!supabase){setSession(null);return;}
    const {data:{subscription}}=supabase.auth.onAuthStateChange((_event,next)=>setSession(next?.user && !next.user.is_anonymous ? next : null));
    return ()=>subscription.unsubscribe();
  },[]);
  if(session===undefined) return <p role="status" className="p-6 text-sm">Checking manufacturing access…</p>;
  if(!session) return <div className="p-6 space-y-4"><Button variant="outline" onClick={onBack}>Back to managed clients</Button><p role="alert">Sign in to view manufacturing enquiries.</p></div>;
  // Remount and discard previous account/token data on auth changes.
  return <Queue key={session.user.id+":"+session.access_token} token={session.access_token} onBack={onBack} mode={mode} initialRequestId={initialRequestId} tenantId={tenantId}/>;
}
function Queue({token,onBack,mode,initialRequestId,tenantId}) {
  const [rows,setRows]=useState([]), [loading,setLoading]=useState(true), [error,setError]=useState(""), [refresh,setRefresh]=useState(0);
  const [search,setSearch]=useState(""), [filter,setFilter]=useState(initialRequestId?"all":"open"), [selected,setSelected]=useState(null);
  useEffect(()=>{
    const controller=new AbortController();
    setRows([]);setSelected(null);setLoading(true);setError("");
    readRpc(token,"admin_list_brands_manufacturing_requests",{},controller.signal).then(data=>{
      if(!Array.isArray(data)||data.some(r=>typeof r?.id!=="string"))throw Error("Invalid response");
      if(!controller.signal.aborted){setRows(data);if(initialRequestId&&data.some(r=>r.id===initialRequestId))setSelected(initialRequestId);}
    }).catch(()=>{if(!controller.signal.aborted)setError("Manufacturing enquiries could not be loaded. Access may be restricted.");})
      .finally(()=>{if(!controller.signal.aborted)setLoading(false);});
    return ()=>controller.abort();
  },[token,refresh,initialRequestId]);
  const filtered=useMemo(()=>rows.filter(r=>{
    const matches=filter==="all"||(filter==="open"?r.status!=="closed":r.status===filter);
    return matches && [r.id,r.snapshot?.brand_name,r.snapshot?.product_name,r.snapshot?.sku,r.status].some(v=>String(v??"").toLowerCase().includes(search.trim().toLowerCase()));
  }),[rows,filter,search]);
  const active=filtered.find(r=>r.id===selected);
  const stats=[["Loaded enquiries",rows.length,"Latest 100 max"],["New",rows.filter(r=>r.status==="new").length,"Awaiting review"],["Reviewing",rows.filter(r=>r.status==="reviewing").length,"Commercial preparation"],["Needs information",rows.filter(r=>r.status==="needs_information").length,"Merchant input"]];
  return <div className="min-h-screen bg-slate-50"><main className="mx-auto max-w-7xl space-y-5 p-4 md:p-8">
    <Button variant="ghost" className="px-0" onClick={onBack}><ArrowLeft className="mr-2 h-4 w-4"/>{mode==="purchasing"?"Purchase orders":"Managed clients"}</Button>
    <header className="flex flex-wrap items-start justify-between gap-4">
      <div><p className="text-xs uppercase tracking-[.18em] text-violet-600 font-semibold">Joint X / Operations</p><h1 className="mt-1 text-3xl font-semibold tracking-tight text-slate-900">{mode==="purchasing"?"Manufacturing purchasing":mode==="production"?"Production & quality":mode==="fulfilment"?"Manufacturing fulfilment":"Manufacturing"}</h1><p className="mt-1 text-sm text-slate-500">{mode==="purchasing"?"Review exact shortages, compatible supplier options and existing purchase orders.":mode==="production"?"Review production specifications, material readiness, artwork and quality requirements.":mode==="fulfilment"?"Review linked collection and courier records, packing evidence and handover requirements.":"Merchant enquiries, commercial readiness and material requirements."}</p></div>
      <Button variant="outline" disabled={loading} onClick={()=>{setRows([]);setSelected(null);setLoading(true);setError("");setRefresh(n=>n+1);}}><RefreshCw className="mr-2 h-4 w-4"/>Refresh</Button>
    </header>
    <div className="flex items-start gap-3 rounded-2xl border border-violet-200 bg-violet-50 p-4 text-sm text-violet-900"><LockKeyhole className="h-5 w-5 shrink-0"/><div><p className="font-semibold">Read-only staging preview</p><p>Manufacturing execution is not deployed. No purchases, reservations, production releases or fulfilment actions are available here.</p></div></div>
    <div className="grid grid-cols-2 gap-3 lg:grid-cols-4">{stats.map(([name,count,description])=><div key={name} className="rounded-2xl border border-slate-200 bg-white p-4"><p className="text-xs text-slate-500">{name}</p><p className="my-1 text-3xl font-semibold tabular-nums text-slate-900">{loading||error?"—":count}</p><p className="text-xs text-slate-500">{description}</p></div>)}</div>
    {error&&<Notice>{error}</Notice>}
    {!loading&&!error&&initialRequestId&&!rows.some(r=>r.id===initialRequestId)&&<Notice>The requested enquiry is not available in this loaded queue. Select an authorised enquiry to continue.</Notice>}
    <div className="grid gap-4 xl:grid-cols-[minmax(0,1fr)_minmax(0,1.25fr)]">
      <Panel title="Manufacturing queue">
        <div className="flex flex-col gap-2 sm:flex-row"><div className="relative flex-1"><Search className="absolute left-3 top-3 h-4 w-4 text-slate-400"/><Input aria-label="Search manufacturing enquiries" className="pl-9" placeholder="Search brand, product, SKU" value={search} onChange={e=>{setSearch(e.target.value);setSelected(null);}}/></div>
        <select aria-label="Filter enquiry status" className="rounded-lg border bg-white px-2 py-2 text-sm" value={filter} onChange={e=>{setFilter(e.target.value);setSelected(null);}}>{["open","new","reviewing","needs_information","closed","all"].map(x=><option value={x} key={x}>{label(x)}</option>)}</select></div>
        {loading?<p role="status" className="py-4 text-sm text-slate-500">Loading enquiries…</p>:error?null:filtered.length===0?<p className="py-6 text-sm text-slate-500">No matching enquiries in the loaded queue.</p>:<div className="space-y-2">{filtered.map(r=><button key={r.id} type="button" aria-pressed={selected===r.id} className={"w-full rounded-xl border p-3 text-left "+(selected===r.id?"border-violet-300 bg-violet-50":"hover:bg-slate-50")} onClick={()=>setSelected(r.id)}><p className="text-xs font-medium uppercase tracking-wide text-slate-500">{text(r.snapshot?.brand_name)}</p><p className="mt-1 font-medium break-words">{text(r.snapshot?.product_name)}</p><p className="mt-1 text-xs text-slate-500">{qty(r.quantity)} units · {label(r.status)} · Due {date(r.deadline)}</p></button>)}</div>}
        <p className="text-xs text-slate-500">Counts describe the loaded enquiry queue, not all orders or live production stages.</p>
      </Panel>
      {active?<Detail key={active.id+":"+active.updated_at+":"+refresh} token={token} row={active} mode={mode} tenantId={tenantId}/>:<Panel title="Readiness review"><div className="py-12 text-center text-slate-500"><Boxes className="mx-auto mb-3 h-8 w-8"/><p className="text-sm">Select an enquiry to inspect its current readiness.</p></div></Panel>}
    </div>
  </main></div>;
}
function Detail({row,token,mode,tenantId}) {
  const [data,setData]=useState({}),[loading,setLoading]=useState(true),[failed,setFailed]=useState([]);
  useEffect(()=>{
    const controller=new AbortController();setLoading(true);setData({});setFailed([]);
    const reports=mode==="production"?{...rpcNames,...productionRpcs}:rpcNames;
    Promise.allSettled(Object.entries(reports).map(async ([key,name])=>{
      const report=await readRpc(token,name,{p_request_id:row.id},controller.signal);
      // Billing returns SQL NULL for an enquiry with no linked quote.
      if(key==="billing"&&report===null)return [key,null];
      if(!report||typeof report!=="object"||Array.isArray(report))throw Error(key);
      if(!["evidence","billing","configuration","mapping"].includes(key)&&report.request_id!==row.id)throw Error(key);
      if(key==="configuration"&&(!Array.isArray(report.quantities)||report.request_quantity!==row.quantity||report.release_enabled!==false))throw Error(key);
      if(key==="mapping"&&(!Array.isArray(report.quantities)||!Array.isArray(report.mapping)||report.release_enabled!==false))throw Error(key);
      if(key==="billing"&&typeof report.quote_id!=="string")throw Error(key);
      return [key,report];
    })).then(results=>{
      if(controller.signal.aborted)return;
      setData(Object.fromEntries(results.filter(r=>r.status==="fulfilled").map(r=>r.value)));
      setFailed(Object.keys(reports).filter((_,i)=>results[i].status==="rejected"));setLoading(false);
    });
    return ()=>controller.abort();
  },[row.id,row.quantity,token,mode]);
  const model=summarizeManufacturing(row,data);
  const timeline=buildManufacturingTimeline(row,data);
  return <div className="min-w-0 space-y-4">
    <Panel title={text(row.snapshot?.product_name)}>
      <p className="text-xs text-slate-500 break-all">Request {row.id}</p>
      <Field name="Merchant" value={text(row.snapshot?.brand_name)}/><Field name="Quantity" value={qty(row.quantity)}/><Field name="Deadline" value={date(row.deadline)}/><Field name="Request status" value={label(row.status)}/>
      <div className="rounded-xl bg-slate-100 p-3"><p className="text-xs text-slate-500">Next review</p><p className="font-semibold">{loading?"Checking readiness…":timeline.inconsistent?"Reports disagree — refresh and reconcile":model.next}</p></div>
      {failed.length>0&&<Notice>Some reports are unavailable or restricted: {failed.join(", ")}. Missing evidence does not imply clearance.</Notice>}
    </Panel>
    {!loading&&<>
    {mode==="purchasing"?<BrandsPurchaseRequirement report={data.stock} orderId={timeline.stages.find(s=>s.key==="order")?.state==="confirmed"?data.payment?.order_id:null} tenantId={tenantId} token={token} blocked={timeline.inconsistent||row.status==="closed"}/>:<div className="rounded-xl border bg-white p-3"><Link className="text-sm font-medium text-violet-700 underline" to={"/PurchaseOrders?view=manufacturing&request="+encodeURIComponent(row.id)}>Review materials in Purchasing</Link></div>}
    {mode==="production"?<BrandsProductionWorkspace row={row} data={data} timeline={timeline}/>:<div className="rounded-xl border bg-white p-3"><Link className="text-sm font-medium text-violet-700 underline" to={"/ManagedClients?view=manufacturing&section=production&request="+encodeURIComponent(row.id)}>Open production & quality brief</Link></div>}
    {mode==="fulfilment"?<BrandsFulfilmentWorkspace row={row} data={data} timeline={timeline} tenantId={tenantId} token={token}/>:<div className="rounded-xl border bg-white p-3"><Link className="text-sm font-medium text-violet-700 underline" to={"/ManagedClients?view=manufacturing&section=fulfilment&request="+encodeURIComponent(row.id)}>Open fulfilment brief</Link></div>}
    <LifecycleTimeline timeline={timeline}/>
    <Panel title="Commercial & financial readiness">
      <Field name="Accepted revision" value={timeline.stages.find(s=>s.key==="quote")?.state==="confirmed"?"Recorded":"Not confirmed"}/>
      <Field name="Invoice" value={timeline.inconsistent?"Requires reconciliation":data.billing?.invoice_number||data.payment?.invoice_id||"Not confirmed"}/>
      <Field name="Invoice total" value={money(data.payment?.invoice_total)}/>
      <Field name="Recorded balance" value={money(data.payment?.recorded_balance)}/>
      <Field name="Ledger status" value={label(data.payment?.ledger_state)}/>
      <Field name="Manual evidence" value={timeline.inconsistent?"Reports disagree — review required":model.adverse?"Adverse evidence — review required":timeline.stages.find(s=>s.key==="payment")?.state==="confirmed"?"Reviewed (not live provider verification)":"Not confirmed"}/>
      <Field name="Preparation" value={data.preparation?.preparation_checks_pass===true?"Checks passed — not release authority":"Not confirmed"}/>
      {model.linked&&!timeline.inconsistent&&<Notice>Order linked: {data.payment.order_id}. Live manufacturing stage tracking is not connected.</Notice>}
    </Panel>
    <Panel title="Materials & stock">
      <Field name="Verified coverage" value={!timeline.inconsistent&&timeline.stages.find(s=>s.key==="materials")?.state==="confirmed"?"Verified by preparation report":"Not confirmed"}/>
      {model.rows.length===0?<p className="text-sm text-slate-500">No stock breakdown available. Do not assume zero shortage.</p>:<div className="space-y-2">{model.rows.map((r,i)=><div key={r.variant_id||i} className="rounded-xl border p-3 space-y-1"><p className="font-medium text-sm">{text(r.sku)} · {text(r.colour)} / {text(r.size)}</p><Field name="Required" value={qty(r.required_qty)}/><Field name="Available" value={qty(r.available_qty)}/><Field name="Reserved for order" value={qty(r.own_reserved_qty)}/><Field name="Shortage" value={qty(r.shortage_qty)}/><p className="text-xs text-slate-500">{label(r.status)} · Count {date(r.balance_verified_at)}</p></div>)}</div>}
    </Panel>
    <Panel title="Blockers and action authority">
      {model.blockers.length>0?<ul className="space-y-1 text-sm text-amber-900">{model.blockers.map(b=><li key={b}>{label(b)}</li>)}</ul>:<p className="text-sm text-slate-500">No blockers returned by the available preparation reports. This is not production clearance.</p>}
      <div className="space-y-2 border-t pt-3">{["Activate order","Approve purchase","Release production","Pick materials","Inspect and pack","Dispatch and deliver"].map(a=><div key={a} className="flex justify-between gap-2 text-sm text-slate-500"><span>{a}</span><span className="flex items-center gap-1"><LockKeyhole className="h-3 w-3"/>Not deployed</span></div>)}</div>
    </Panel>
    </>}
  </div>;
}

const stageStyle = {
  confirmed: {label:"Recorded / checked",icon:CheckCircle2,style:"bg-emerald-50 text-emerald-800"},
  pending: {label:"Pending",icon:Clock3,style:"bg-slate-100 text-slate-700"},
  review: {label:"Review required",icon:AlertCircle,style:"bg-amber-50 text-amber-900"},
  unavailable: {label:"Unavailable",icon:Circle,style:"bg-slate-100 text-slate-600"},
  not_connected: {label:"Not connected",icon:LockKeyhole,style:"bg-slate-100 text-slate-600"},
};
function LifecycleTimeline({timeline}) {
  return <Panel title="Manufacturing lifecycle">
    <p className="text-xs text-slate-500">Evidence by stage, not a completion percentage or a live event history. A recorded link does not authorise the next action.</p>
    {timeline.inconsistent&&<Notice>Linked reports disagree. Refresh and reconcile before relying on this view.</Notice>}
    <ol className="space-y-0" aria-label="Manufacturing lifecycle">
      {timeline.stages.map((step,index)=>{
        const status=stageStyle[step.state]||stageStyle.unavailable;
        const Icon=status.icon;
        return <li key={step.key} className="relative flex gap-3 pb-4 last:pb-0">
          {index<timeline.stages.length-1&&<div aria-hidden="true" className="absolute left-[15px] top-8 bottom-0 w-px bg-slate-200"/>}
          <span className={"relative flex h-8 w-8 shrink-0 items-center justify-center rounded-full "+status.style}><Icon aria-hidden="true" className="h-4 w-4"/></span>
          <div className="min-w-0 flex-1 pt-1">
            <div className="flex flex-wrap items-center justify-between gap-1"><h4 className="text-sm font-semibold">{step.title}</h4><span className={"rounded-full px-2 py-0.5 text-[11px] font-medium "+status.style}>{status.label}</span></div>
            <p className="mt-1 break-words text-xs leading-5 text-slate-500">{step.detail}</p>
            {step.reference&&<p className="mt-1 break-all text-xs font-medium text-slate-600">{step.reference}</p>}
          </div>
        </li>;
      })}
    </ol>
  </Panel>;
}
