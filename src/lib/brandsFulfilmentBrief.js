// Read-only legacy order evidence. Never infers verified packing, dispatch, delivery, or clearance.
export function buildFulfilmentBrief({order,tenantId,link,blocked=false}={}){
 const str=x=>typeof x==="string"&&x.trim().length>0;
 const clean=x=>str(x)?x.trim():null;
 const empty={state:"unavailable",record:null,issues:[],actionsEnabled:false};
 if(blocked)return {...empty,state:"reconcile"};
 if(!link||link.relation_state!=="linked"||![link.order_id,link.invoice_id,link.quote_id,tenantId].every(str))return {...empty,state:"awaiting_link"};
 if(!order)return {...empty,state:"not_visible"};
 if(order.id!==link.order_id||order.tenant_id!==tenantId||order.source_invoice_id!==link.invoice_id||order.source_quote_id!==link.quote_id)return {...empty,state:"reconcile"};
 const type=clean(order.fulfillment_type),raw=clean(order.courier)?.toLowerCase()??null;
 const courier=["pep_paxi","paxi","pep paxi","pep-paxi","pep_ paxi","pep"].includes(raw)?"pep_paxi":["the_courier_guy","courier_guy","the courier guy","courier guy","tcg"].includes(raw)?"the_courier_guy":raw;
 const tracking=clean(order.tracking_number),paxi=clean(order.pep_code);
 const method=type==="collection"?"collection":type==="courier"&&courier==="pep_paxi"?"paxi":type==="courier"&&courier==="the_courier_guy"?"courier_guy":type==="courier"?"courier_unspecified":type==="service_only"?"service_only":"unknown";
 const issues=[];
 if(order.is_test===true||order.excluded_from_reports===true)issues.push("Test or excluded order — not a live fulfilment record.");
 if(clean(order.production_hold_reason))issues.push("An operational hold is recorded on the order.");
 if(["unknown","courier_unspecified","service_only"].includes(method))issues.push("Supported garment fulfilment method not confirmed.");
 if(method==="collection"&&(courier||tracking||paxi))issues.push("Collection has courier details; reconcile before handover.");
 if(method==="paxi"&&!paxi)issues.push("PAXI code not recorded.");
 if(["paxi","courier_guy"].includes(method)&&!tracking)issues.push("Tracking reference not recorded.");
 if(method==="courier_guy"&&paxi)issues.push("Unexpected PAXI code on Courier Guy order.");
 const record={number:clean(order.order_number),method,courier,tracking,paxi,shippingMethod:clean(order.shipping_method),status:clean(order.status),stage:clean(order.pipeline_stage)};
 return {state:issues.length?"review":"recorded",record,issues,actionsEnabled:false};
}
