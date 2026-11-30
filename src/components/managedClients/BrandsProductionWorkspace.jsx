import { LockKeyhole, ClipboardCheck, Boxes, Shirt, PackageCheck, AlertCircle } from "lucide-react";
import { buildProductionBrief } from "@/lib/brandsProductionBrief";

const label=v=>typeof v==="string"&&v.trim()?v.replaceAll("_"," "):"Not recorded";
const quantity=v=>Number.isSafeInteger(v)&&v>=0?String(v):"Not verified";
const states={
 configuration_unavailable:"Production configuration unavailable.",
 configuration_review:"Check the saved size and colour split against the customer quantity.",
 mapping_review:"Review the exact garment mapping and its revision.",
 acceptance_review:"The current configuration and mapping are not confirmed against the accepted quote.",
 artwork_review:"Decoration or custom work requires separate production and artwork approval. Blank-only execution does not apply.",
 awaiting_order:"Await a verified OPPS order link.",
 materials_review:"Exact order-specific material reservations are not confirmed.",
 reviewed_not_released:"Commercial mapping and reservations reported. Production execution remains locked.",
 reconcile:"Reports disagree. Refresh and reconcile before relying on this brief.",
 closed:"Enquiry closed. No new production action is available."
};
function Section({title,icon:Icon,children}){
 return <section className="space-y-3 rounded-2xl border border-slate-200 bg-white p-4 md:p-5"><div className="flex items-center gap-2"><Icon className="h-5 w-5 text-violet-600"/><h3 className="font-semibold">{title}</h3></div>{children}</section>;
}
function Field({name,value}){
 return <div className="flex flex-wrap items-start justify-between gap-2 text-sm"><span className="text-slate-500">{name}</span><span className="max-w-full break-words font-medium text-right">{value}</span></div>;
}
function Locked({children}){
 return <div className="flex gap-2 items-start rounded-xl bg-slate-100 p-3 text-xs text-slate-600"><LockKeyhole className="mt-0.5 h-4 w-4 shrink-0"/><span>{children}</span></div>;
}
function ReferenceChecks({checks}){
 return <ul className="space-y-2 text-sm text-slate-700">{checks.map(x=><li className="flex items-start gap-2" key={x}><ClipboardCheck className="mt-0.5 h-4 w-4 shrink-0 text-slate-400"/><span>{x}</span></li>)}</ul>;
}
export default function BrandsProductionWorkspace({row,data,timeline}){
 const model=buildProductionBrief(row,data,timeline);
 const raw=row?.snapshot?.manufacturing||{};
 const fields=[["Material",raw.garmentMaterial],["GSM",raw.garmentGsm],["Fit",raw.fit],["Colour",raw.garmentColor],["Print method",raw.printMethod],["Placement",raw.placement],["Print size",raw.printSize],["Print locations",raw.printLocations],["Artwork status",raw.artworkStatus]];
 const names=v=>Array.isArray(v)?v.filter(x=>typeof x==="string"&&x.trim()).join(", "):"";
 const briefFields=fields.filter(([,v])=>typeof v==="string"&&v.trim()||typeof v==="number"&&Number.isFinite(v));
 return <div className="min-w-0 space-y-4">
  <section className="rounded-2xl border border-violet-200 bg-violet-50 p-4 text-violet-900">
   <p className="text-xs font-semibold uppercase tracking-widest">OPPS / Production & quality</p>
   <h3 className="mt-1 text-lg font-semibold">Production brief</h3>
   <p role="status" className="mt-2 flex items-start gap-2 text-sm"><AlertCircle className="mt-0.5 h-4 w-4 shrink-0"/>{states[model.state]}</p>
   <p className="mt-2 text-xs">Read-only evidence review. Not a production ticket or permission to start work.</p>
  </section>
  <Section title="Commercial specification" icon={Shirt}>
   <Field name="Production scope" value={label(model.scope)}/>
   <Field name="Configuration revision" value={model.revision>0?model.revision:"Not saved"}/>
   <Field name="Inventory mapping revision" value={model.mappingRevision>0?model.mappingRevision:"Not confirmed"}/>
   <Field name="Quantity split" value={model.validQuantities?"Matches request":"Review required"}/>
   <Field name="Mapping identity" value={model.exactMap?"Exact current mapping reported":"Not confirmed"}/>
   <Field name="Accepted binding" value={model.accepted?"Matching accepted quote revision":"Not confirmed"}/>
   {model.quantities.length>0&&<div className="space-y-1 border-t pt-3">{model.quantities.map(q=><Field key={JSON.stringify([q.size,q.colour])} name={q.colour+" / "+q.size} value={quantity(q.quantity)+" units"}/>)}</div>}
   {typeof data.configuration?.notes==="string"&&data.configuration.notes.trim()&&<div className="rounded-xl bg-slate-50 p-3 text-sm whitespace-pre-wrap break-words"><p className="mb-1 text-xs font-medium text-slate-500">Saved configuration instructions (verify accepted binding)</p>{data.configuration.notes}</div>}
  </Section>
  <Section title="Materials & picking reference" icon={Boxes}>
   <Field name="Order-specific reservations" value={model.reserved?"Exact reserved quantities reported":"Not confirmed"}/>
   {model.lines.length>0?model.lines.map(l=><div key={l.variantId} className="rounded-xl border p-3 space-y-2"><p className="font-medium text-sm break-words">{l.sku} · {l.colour} / {l.size}</p><Field name="Required quantity" value={quantity(l.quantity)}/><Field name="Reported reserved quantity" value={quantity(l.reservedQty)}/><Field name="Picked / consumed" value="Not connected"/></div>):<p className="text-sm text-slate-500">No exact current material list confirmed. Resolve the configuration and inventory mapping first.</p>}
   <Locked>Release production and record stock picking — not deployed. A reservation does not prove a garment has been picked.</Locked>
  </Section>
  <Section title="Artwork & branding" icon={Shirt}>
   <p className="text-sm">{model.blankReview?"Blank-only scope and accepted binding match the available brief; no decoration selections reported.":"Artwork, placement, treatments and any custom requirements require review. Do not treat the customer brief as artwork approval."}</p>
   <p className="text-xs text-slate-500">Original submitted enquiry details — not approved artwork.</p>
   {briefFields.map(([name,value])=><Field key={name} name={name} value={String(value)}/>)}
   {names(raw.printNames)&&<Field name="Requested print selections" value={names(raw.printNames)}/>}
   {names(raw.addonNames)&&<Field name="Requested add-ons" value={names(raw.addonNames)}/>}
   {typeof raw.notes==="string"&&raw.notes.trim()&&<p className="text-sm whitespace-pre-wrap break-words">{raw.notes}</p>}
   <Locked>Approved artwork revision and print execution are not connected to this blank-garment pilot.</Locked>
  </Section>
  <Section title="Quality inspection reference" icon={ClipboardCheck}>
   <p className="text-xs text-slate-500">Reference checks only — these do not record a pass or fail.</p>
   <ReferenceChecks checks={["Verify garment SKU, colour and size against the accepted specification.","Check each garment for damage, defects and visible contamination.","Count accepted and rejected garments for every exact variant.","Record defects and supporting evidence before approving packing."]}/>
   <Field name="Accepted / rejected quantities" value="Not connected"/>
   <Field name="Inspection evidence" value="Not connected"/>
   <Locked>Record inspection, defect report and quality hold — not deployed.</Locked>
  </Section>
  <Section title="Packing & operational handover" icon={PackageCheck}>
   <ReferenceChecks checks={["Confirm that every packed garment passed quality inspection.","Reconcile packed quantities with the accepted manifest.","Check packaging and customer branding instructions.","Confirm handover reference and parcel count independently of the inspector."]}/>
   <Field name="Packed quantity" value="Not connected"/>
   <Field name="Parcel count" value="Not connected"/>
   <Locked>Confirm packing and mark ready — not deployed. No dispatch or collection is authorised.</Locked>
  </Section>
 </div>;
}
