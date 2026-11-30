import { useEffect, useState } from "react";
import { Truck, Store, PackageCheck, LockKeyhole, AlertCircle } from "lucide-react";
import { buildFulfilmentBrief } from "@/lib/brandsFulfilmentBrief";

const names={collection:"Customer collection",paxi:"PEP PAXI",courier_guy:"The Courier Guy",courier_unspecified:"Courier — not confirmed",service_only:"Service only",unknown:"Not confirmed"};
const fields="id,tenant_id,source_invoice_id,source_quote_id,order_number,status,pipeline_stage,fulfillment_type,courier,tracking_number,pep_code,shipping_method,production_hold_reason,is_test,excluded_from_reports";
const clean=v=>typeof v==="string"&&v.trim()?v.replaceAll("_"," "):"Not recorded";
function Field({name,value}){
 return <div className="flex flex-wrap justify-between gap-2 text-sm"><span className="text-slate-500">{name}</span><span className="max-w-full break-all font-medium text-right">{value||"Not recorded"}</span></div>;
}
export default function BrandsFulfilmentWorkspace({row,data,timeline,tenantId,token}){
 const blocked=timeline.inconsistent||row.status==="closed";
 const link=timeline.stages.find(s=>s.key==="order")?.state==="confirmed"?{relation_state:data.payment?.relation_state,order_id:data.payment?.order_id,invoice_id:data.payment?.invoice_id,quote_id:data.billing?.quote_id}:null;
 const key=!blocked&&link?.relation_state==="linked"&&[tenantId,link.order_id,link.invoice_id,link.quote_id].every(v=>typeof v==="string"&&v.trim())?[tenantId,link.order_id,link.invoice_id,link.quote_id].join(":"):null;
 const [loaded,setLoaded]=useState({key:null,status:"idle",order:null});
 useEffect(()=>{
  const controller=new AbortController();
  if(!key||!token||import.meta.env.VITE_SUPABASE_URL!=="https://tijiamrfnxrbitafiflj.supabase.co"||import.meta.env.VITE_BRANDS_SANDBOX!=="true")return ()=>controller.abort();
  setLoaded({key,status:"loading",order:null});
  const [t,o,i,q]=key.split(":");
  const params=new URLSearchParams({select:fields,tenant_id:"eq."+t,id:"eq."+o,source_invoice_id:"eq."+i,source_quote_id:"eq."+q,limit:"2"});
  fetch(import.meta.env.VITE_SUPABASE_URL+"/rest/v1/orders?"+params.toString(),{cache:"no-store",signal:controller.signal,headers:{apikey:import.meta.env.VITE_SUPABASE_ANON_KEY,Authorization:"Bearer "+token}})
   .then(r=>{if(!r.ok)throw Error("Order unavailable");return r.json();})
   .then(rows=>{if(!Array.isArray(rows)||rows.length>1)throw Error("Order relation mismatch");if(!controller.signal.aborted)setLoaded({key,status:"ready",order:rows[0]||null});})
   .catch(()=>{if(!controller.signal.aborted)setLoaded({key,status:"error",order:null});});
  return ()=>controller.abort();
 },[key,token]);
 const current=loaded.key===key?loaded:{status:"loading",order:null};
 const model=buildFulfilmentBrief({order:current.order,tenantId,link,blocked});
 const record=model.record;
 const notice=blocked?"Enquiry closed or linked reports disagree. Resolve before relying on fulfilment.":!key?"Await a verified invoice and customer-order link.":current.status==="loading"?"Loading the exact linked order…":current.status==="error"?"Order read unavailable or restricted.":model.state==="not_visible"?"No matching order is visible. This is not proof that it does not exist.":model.state==="reconcile"?"Order identity does not match the verified document links.":model.state==="review"?"Review the recorded delivery details.":"Existing order details recorded; not proof of manufacturing handover.";
 return <div className="space-y-4">
  <section className="rounded-2xl border border-violet-200 bg-violet-50 p-4 text-violet-900"><p className="text-xs font-semibold uppercase tracking-widest">OPPS / Fulfilment</p><h3 className="mt-1 text-lg font-semibold">Dispatch & collection brief</h3><p role="status" className="mt-2 text-sm">{notice}</p><p className="mt-2 text-xs">Read-only legacy order evidence. Manufacturing packing and handover history is not connected.</p></section>
  <section className="space-y-3 rounded-2xl border bg-white p-4 md:p-5">
   <div className="flex items-center gap-2"><Truck className="h-5 w-5 text-violet-600"/><h3 className="font-semibold">Recorded delivery instructions</h3></div>
   <Field name="Order reference" value={record?.number}/>
   <Field name="Fulfilment method" value={record?names[record.method]:"Not confirmed"}/>
   <Field name="Recorded shipping option" value={record?.shippingMethod}/>
   {record&&record.method!=="collection"&&<><Field name="Courier" value={clean(record.courier)}/><Field name="Tracking reference" value={record.tracking}/>{(record.method==="paxi"||record.paxi)&&<Field name="PAXI code" value={record.paxi}/>}</>}
   <Field name="Existing OPPS order status" value={clean(record?.status)}/>
   <Field name="Existing OPPS pipeline stage" value={clean(record?.stage)}/>
   {model.issues.length>0&&<div className="rounded-xl bg-amber-50 p-3 text-sm text-amber-900"><p className="flex items-center gap-2 font-medium"><AlertCircle className="h-4 w-4"/>Review required</p><ul className="mt-2 list-disc space-y-1 pl-5">{model.issues.map(i=><li key={i}>{i}</li>)}</ul></div>}
   <p className="text-xs text-slate-500">No live carrier request, tracking lookup, address validation or collection notification is made.</p>
  </section>
  <section className="space-y-3 rounded-2xl border bg-white p-4 md:p-5"><div className="flex items-center gap-2"><PackageCheck className="h-5 w-5 text-violet-600"/><h3 className="font-semibold">Packing & handover reference</h3></div>
   {[
    ["Quality and packing evidence","Not connected"],
    ["Parcel count","Not connected"],
    ["Courier handover evidence","Not connected"],
    ["Customer collection evidence","Not connected"],
    ["Independent delivery confirmation","Not connected"]
   ].map(([name,value])=><Field key={name} name={name} value={value}/>)}
   <div className="rounded-xl bg-slate-50 p-3 text-xs text-slate-600">A ready, shipped or delivered legacy status does not establish verified manufacturing packing, handover or delivery.</div>
  </section>
  <section className="space-y-3 rounded-2xl border bg-white p-4 md:p-5"><div className="flex items-center gap-2"><Store className="h-5 w-5 text-violet-600"/><h3 className="font-semibold">Supported handover workflows</h3></div>
   {[
    ["Collection","Verify collection point, recipient and signed handover."],
    ["PEP PAXI","Verify destination, PAXI code and parcel tracking reference."],
    ["The Courier Guy","Verify destination, courier tracking and proof of delivery."]
   ].map(([title,desc])=><div key={title} className="rounded-xl border p-3"><p className="text-sm font-medium">{title}</p><p className="mt-1 text-xs text-slate-500">{desc}</p></div>)}
   <div className="flex items-start gap-2 rounded-xl bg-slate-100 p-3 text-sm text-slate-600"><LockKeyhole className="mt-0.5 h-4 w-4 shrink-0"/><span>Confirm collection, dispatch or delivery — not deployed. This view does not authorise release of customer goods.</span></div>
  </section>
 </div>;
}
