import { useEffect, useState } from "react";
import { LockKeyhole, AlertCircle } from "lucide-react";
import { buildPurchaseRequirement } from "@/lib/brandsPurchaseRequirement";
const money=cents=>Number.isSafeInteger(cents)?new Intl.NumberFormat("en-ZA",{style:"currency",currency:"ZAR"}).format(cents/100):"Not available";
const currency=value=>typeof value==="number"&&Number.isFinite(value)?new Intl.NumberFormat("en-ZA",{style:"currency",currency:"ZAR"}).format(value):"Not recorded";
const label=value=>String(value??"Not recorded").replaceAll("_"," ");
const messages={
 unavailable:"Stock report unavailable or records disagree. No estimate can be prepared.",
 review:"Resolve stock or specification blockers before preparing a purchase.",
 unverified:"Exact stock quantities are not verified. Do not assume zero shortage.",
 covered:"No shortage in the verified assessment. This is not a stock reservation.",
 no_single_supplier:"No single compatible supplier covers every shortage in the returned candidates. Review mappings; split orders are not supported in this pilot.",
 select_supplier:"Select a supplier that covers all shortage lines.",
 select_variants:"Confirm an exact supplier SKU for each shortage.",
 estimate:"Indicative material subtotal based on recorded supplier costs. Obtain a current quote and verify availability before any purchase."
};
export default function BrandsPurchaseRequirement({report,orderId,tenantId,token,blocked=false}){
 const [supplier,setSupplier]=useState(""),[selections,setSelections]=useState({});
 const model=buildPurchaseRequirement(blocked?null:report,supplier,selections);
 return <section className="space-y-4 rounded-2xl border border-slate-200 bg-white p-4 md:p-5">
  <header><p className="text-xs uppercase tracking-widest text-violet-600 font-semibold">OPPS / Purchasing</p><h3 className="mt-1 text-lg font-semibold">Material purchase requirement</h3><p className="text-xs text-slate-500">One enquiry · exact shortages · one compatible supplier</p></header>
  <div className="flex gap-2 rounded-xl bg-amber-50 p-3 text-sm text-amber-900"><AlertCircle className="mt-0.5 h-4 w-4 shrink-0"/><span>{messages[model.state]}</span></div>
  {model.lines.length>0&&<>
   <label className="block text-sm font-medium">Supplier covering all shortage lines<select aria-label="Select compatible supplier" className="mt-1 w-full rounded-lg border bg-white p-2" value={supplier} onChange={e=>{setSupplier(e.target.value);setSelections({});}}><option value="">Select supplier</option>{model.suppliers.map(s=><option key={s.id} value={s.id}>{s.name}</option>)}</select></label>
   <div className="space-y-3">{model.lines.map(l=><div key={l.variantId} className="space-y-2 rounded-xl border p-3">
    <div className="flex flex-wrap justify-between gap-2"><div><p className="font-semibold text-sm">{l.sku||"Variant"} · {l.colour||"—"} / {l.size||"—"}</p><p className="text-xs text-slate-500">Exact reported shortage</p></div><p className="font-semibold text-amber-800">{l.quantity} units</p></div>
    {l.options?.length>0?<label className="block text-xs font-medium">Supplier SKU<select className="mt-1 w-full rounded-lg border p-2 text-sm" value={l.selected?.supplier_variant_id||""} onChange={e=>setSelections(old=>({...old,[l.variantId]:e.target.value}))}><option value="">Choose exact SKU</option>{l.options.map(c=><option key={c.supplier_variant_id} value={c.supplier_variant_id}>{c.supplier_sku} · {currency(c.unit_cost)}</option>)}</select></label>:<div className="space-y-1">{l.candidates.length?l.candidates.map(c=><p key={c.supplier_variant_id} className="text-xs text-slate-600 break-words">{c.supplier_name||c.supplier_id} · {c.supplier_sku} · {currency(c.unit_cost)} / unit</p>):<p className="text-xs text-slate-500">No valid recorded candidate.</p>}</div>}
    {l.selected&&<div className="flex flex-wrap justify-between gap-2 text-xs"><span>Recorded lead time: {Number.isFinite(l.selected.lead_time_days)?l.selected.lead_time_days+" days":"Not recorded"}</span><span className="font-medium">{money(l.lineCents)}</span></div>}
   </div>)}</div>
   <div className="flex items-center justify-between gap-3 rounded-xl bg-slate-50 p-3"><div><p className="text-xs text-slate-500">Indicative materials only</p><p className="text-xl font-semibold">{money(model.subtotalCents)}</p></div><p className="max-w-[11rem] text-right text-xs text-slate-500">Excludes tax, freight and supplier quote confirmation</p></div>
  </>}
  <LinkedPurchases orderId={blocked?null:orderId} tenantId={tenantId} token={token}/>
  <div className="flex items-start gap-2 border-t pt-3 text-sm text-slate-600"><LockKeyhole className="mt-0.5 h-4 w-4 shrink-0"/><div><p className="font-medium">Create draft, approve and receive — not deployed</p><p className="text-xs">This preview does not create purchase orders, reserve stock or contact suppliers. Do not recreate a manufacturing purchase manually from this estimate.</p></div></div>
 </section>;
}
function LinkedPurchases({orderId,tenantId,token}){
 const [state,setState]=useState({key:null,status:"idle",rows:[]});
 const key=orderId&&tenantId?tenantId+":"+orderId:null;
 useEffect(()=>{
  const controller=new AbortController();
  if(!key||!token)return ()=>controller.abort();
  const params=new URLSearchParams({select:"id,po_number,status,supplier_name,total_amount,total,expected_delivery,is_archived,tenant_id,linked_order_id",tenant_id:"eq."+tenantId,linked_order_id:"eq."+orderId,order:"created_at.desc",limit:"51"});
  setState({key,status:"loading",rows:[]});
  fetch(import.meta.env.VITE_SUPABASE_URL+"/rest/v1/purchase_orders?"+params.toString(),{cache:"no-store",signal:controller.signal,headers:{apikey:import.meta.env.VITE_SUPABASE_ANON_KEY,Authorization:"Bearer "+token}})
   .then(r=>{if(!r.ok)throw Error("PO read unavailable");return r.json();})
   .then(rows=>{if(!Array.isArray(rows)||rows.some(r=>r?.tenant_id!==tenantId||r.linked_order_id!==orderId||typeof r.id!=="string"))throw Error("PO scope mismatch");if(!controller.signal.aborted)setState({key,status:"ready",rows});})
   .catch(()=>{if(!controller.signal.aborted)setState({key,status:"error",rows:[]});});
  return ()=>controller.abort();
 },[key,orderId,tenantId,token]);
 const current=state.key===key?state:{status:"loading",rows:[]};
 return <div className="space-y-2 border-t pt-3"><h4 className="text-sm font-semibold">Existing linked purchase orders</h4>
  {!key?<p className="text-xs text-slate-500">A verified customer-order link is required to look up existing purchase orders.</p>:current.status==="loading"?<p role="status" className="text-xs">Loading linked purchases…</p>:current.status==="error"?<p role="alert" className="text-xs text-amber-800">Linked purchase-order read unavailable or restricted.</p>:!current.rows.length?<p className="text-xs text-slate-500">No purchase orders visible for this exact order and workspace. This is not proof that no purchase exists.</p>:<div className="space-y-2">{current.rows.slice(0,50).map(r=><div key={r.id} className="rounded-lg border p-2 text-xs"><div className="flex flex-wrap justify-between gap-2"><strong>{r.po_number||r.id}</strong><span>{label(r.status)}{r.is_archived?" · archived":""}</span></div><p>{r.supplier_name||"Supplier not recorded"} · {currency(r.total_amount??r.total)}</p><p>Expected: {r.expected_delivery||"Not recorded"}</p></div>)}{current.rows.length>50&&<p className="text-xs">Showing the first 50 visible records.</p>}</div>}
  <p className="text-xs text-slate-500">Canonical OPPS links only; receipt history and manufacturing approval authority are not connected.</p>
 </div>;
}
