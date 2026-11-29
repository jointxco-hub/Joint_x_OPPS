import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { supabase } from "@/lib/supabaseClient";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { RefreshCw } from "lucide-react";

const money = cents => new Intl.NumberFormat("en-ZA",{style:"currency",currency:"ZAR"}).format(Number(cents)/100);
const label = x => String(x || "—").replaceAll("_"," ");
export default function BrandsFoundingOverview() {
  const [search,setSearch]=useState("");
  const [status,setStatus]=useState("all");
  const {data,error,isLoading,isFetching,refetch}=useQuery({
    queryKey:["brands-founding-overview"],
    queryFn:async()=>{
      if(!supabase)throw Error("Database unavailable");
      const {data,error}=await supabase.rpc("admin_get_brands_founding_overview");
      if(error||!data)throw Error("Brands dashboard unavailable or access denied.");
      return data;
    },
    retry:false,staleTime:0,gcTime:0,refetchOnMount:"always",
  });
  if(isLoading)return <p role="status" className="rounded-xl bg-white p-5 text-sm">Loading Brands overview…</p>;
  if(error||!data)return <section className="rounded-xl border bg-white p-5"><p role="alert" className="text-sm">Brands dashboard unavailable or access denied. No figures have been substituted.</p><Button variant="outline" className="mt-3" onClick={()=>refetch()}>Retry</Button></section>;
  const rows=(data.reservations||[]).filter(r=>(status==="all"||r.status===status)&&[r.brand_name,r.slug,r.plan_code,r.source].some(x=>String(x||"").toLowerCase().includes(search.trim().toLowerCase())));
  return <section className="rounded-2xl bg-white border p-5 space-y-5">
    <header className="flex flex-wrap justify-between gap-3"><div><p className="text-xs uppercase tracking-widest text-slate-500">Joint X / Brands</p><h2 className="text-xl font-semibold mt-1">Founding membership</h2><p className="text-sm text-slate-500 mt-1">Read-only onboarding and payment overview</p></div><Button variant="outline" onClick={()=>refetch()} disabled={isFetching}><RefreshCw className="mr-2 h-4 w-4"/>Refresh</Button></header>
    <p className="text-xs text-slate-600">Reservations: {data.gates?.holds_enabled?"Open":"Closed"} · Payments: {data.gates?.payments_enabled?"Open":"Closed"}</p>
    <div className="grid gap-3 sm:grid-cols-2 xl:grid-cols-4">{[["Reservations",data.reservation_count],["Reconciled live reservations",data.live_paid_reservations],["Initial payments (reconciled)",money(data.reconciled_initial_payment_cents)],["Monthly capacity projection",money(data.capacity_monthly_projection_cents)]].map(([k,v])=><div key={k} className="rounded-xl border p-4"><p className="text-xs text-slate-500">{k}</p><p className="text-2xl font-semibold mt-2">{v}</p></div>)}</div>
    <p className="text-xs text-slate-500">Initial payments exclude refunded reservations and sandbox transactions. These are not net settled funds or recurring revenue.</p>
    <div className="grid gap-3 md:grid-cols-3">{(data.plans||[]).map(p=><div key={p.code} className="rounded-xl bg-slate-50 p-4"><h3 className="capitalize font-semibold">{p.code}</h3><p className="text-sm mt-1">{money(p.price_cents)}/month · {p.product_limit} product slots</p><div className="h-2 rounded-full bg-slate-200 mt-4 overflow-hidden"><div className="h-full bg-violet-500" style={{width:Math.min(100,p.occupied/Math.max(1,p.capacity)*100)+"%"}}/></div><p className="text-xs mt-2">{p.remaining} available / {p.capacity} · {p.live_paid} reconciled live</p></div>)}</div>
    <div className="flex flex-wrap gap-3"><Input value={search} onChange={e=>setSearch(e.target.value)} placeholder="Search brand, slug, package…" className="max-w-sm"/><select aria-label="Reservation status" value={status} onChange={e=>setStatus(e.target.value)} className="rounded-md border px-3 text-sm">{["all","held","payment_pending","reserved","active","expired","cancelled","refunded"].map(s=><option key={s} value={s}>{label(s)}</option>)}</select></div>
    <p className="text-xs text-slate-500">Showing {rows.length} of latest {Math.min(data.reservation_count,250)} reservations. Totals cover all records.</p>
    {rows.length===0?<p className="text-sm text-slate-500 py-6 text-center">No matching founding reservations.</p>:<div className="overflow-x-auto"><table className="w-full text-sm text-left"><thead className="text-xs text-slate-500"><tr>{["Brand / address","Package","Reservation","Payment","Draft","Tenant"].map(t=><th className="p-3" key={t}>{t}</th>)}</tr></thead><tbody>{rows.map(r=><tr key={r.id} className="border-t"><td className="p-3"><p className="font-medium">{r.brand_name||r.slug}</p><p className="text-xs text-slate-500">{r.slug}</p></td><td className="p-3 capitalize">{r.plan_code}</td><td className="p-3">{label(r.status)}</td><td className="p-3">{r.reconciled_live?"Reconciled live":r.payment_environment?label(r.payment_environment)+" / "+label(r.payment_status):"None"}</td><td className="p-3">{r.saved_draft?r.draft_product_count+" products · rev "+r.revision:"Not saved"}</td><td className="p-3">{r.tenant_linked?label(r.tenant_status):"Not provisioned"}</td></tr>)}</tbody></table></div>}
    <p className="text-xs text-slate-500">Provisioning, approval, refunds, renewals and publishing controls are intentionally unavailable here.</p>
  </section>;
}
