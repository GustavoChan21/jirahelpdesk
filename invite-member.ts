import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2.119.0";

const cors={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization, x-client-info, apikey, content-type"};
const PROD_APP_URL="https://jiratrobbu.vercel.app/";
const PERMISSIONS=["view_dashboard","view_tickets","create_tickets","edit_tickets","delete_tickets","manage_sprints","qa_review","manage_helpdesk","manage_staff","manage_products","manage_ticket_fields","manage_settings","view_infrastructure","manage_infrastructure","infra_manage_services","infra_manage_payments","infra_manage_funds","infra_manage_requests","infra_reconcile_funds","infra_delete_services","infra_delete_payments","infra_delete_funds","infra_edit_payments","infra_edit_requests","infra_delete_requests","view_training","use_assistant_jira","manage_training_resources","manage_training_templates","view_training_report","view_knowledge","create_knowledge","edit_own_knowledge","publish_own_knowledge","edit_knowledge","delete_knowledge","view_vacations","request_vacations","manage_vacations","delete_approved_vacations","view_partners","create_partners","edit_partners","delete_partners","manage_partner_inventory","add_partner_comments","delete_partner_comments","use_image_compressor"] as const;

function safeRedirect(value:unknown){
  try{
    const u=new URL(String(value||PROD_APP_URL));
    if(u.protocol==="https:"&&((u.hostname==="jiratrobbu.vercel.app")||(u.hostname==="gustavochan21.github.io"&&(u.pathname==="/jiratrobbu"||u.pathname.startsWith("/jiratrobbu/")))))return u.toString();
  }catch{}
  return PROD_APP_URL;
}
function randomPassword(){
  const chars="ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%";
  const a=new Uint32Array(18);crypto.getRandomValues(a);
  return Array.from(a,n=>chars[n%chars.length]).join("");
}
function passwordError(value:string){
  if(value.length<10)return "La contraseña debe tener al menos 10 caracteres.";
  if(!/[A-Z]/.test(value)||!/[a-z]/.test(value)||!/[0-9]/.test(value)||!/[!@#$%&*?_\-+.]/.test(value))return "La contraseña debe incluir mayúscula, minúscula, número y símbolo.";
  return "";
}
function legacyRole(value:string){
  if(value==="reporter")return {code:"consulta",extra:{create_tickets:true}};
  if(value==="viewer")return {code:"consulta",extra:{}};
  return {code:value,extra:{}};
}
function cleanOverrides(raw:Record<string,unknown>|null|undefined,extra:Record<string,boolean>={}){
  const out:Record<string,boolean>={...extra};
  for(const k of PERMISSIONS)if(typeof raw?.[k]==="boolean")out[k]=raw[k] as boolean;
  return out;
}
async function findUserByEmail(admin:any,email:string){
  for(let page=1;page<=20;page++){
    const {data,error}=await admin.auth.admin.listUsers({page,perPage:100});
    if(error)throw error;
    const found=data.users.find((u:any)=>u.email?.toLowerCase()===email);
    if(found)return found;
    if(data.users.length<100)break;
  }
  return null;
}
function memberPermission(member:any, role:any, permission:string){
  if(member?.role==="superadmin")return true;
  if(typeof member?.permissions?.[permission]==="boolean")return member.permissions[permission];
  if(typeof role?.permissions?.[permission]==="boolean")return role.permissions[permission];
  if(["view_infrastructure","manage_infrastructure","infra_manage_services","infra_manage_payments","infra_manage_funds","infra_manage_requests","infra_reconcile_funds","infra_delete_services","infra_delete_payments","infra_delete_funds","infra_edit_payments","infra_edit_requests","infra_delete_requests"].includes(permission))return false;
  if(permission==="view_training")return true;
  if(permission==="use_assistant_jira")return (role?.base_role||member?.role)==="dev";
  if(["manage_training_resources","manage_training_templates","view_training_report"].includes(permission))return false;
  const base=role?.base_role||member?.role||"consulta";
  const defaults:any={
    superadmin:Object.fromEntries(PERMISSIONS.map(k=>[k,true])),
    admin:Object.fromEntries(PERMISSIONS.map(k=>[k,true])),
    pm:{view_dashboard:true,view_tickets:true,create_tickets:true,edit_tickets:true,delete_tickets:true,manage_sprints:true,qa_review:true,manage_helpdesk:true,manage_ticket_fields:true,view_knowledge:true,create_knowledge:true,edit_knowledge:true,view_vacations:true,request_vacations:true,manage_vacations:true},
    dev:{view_dashboard:true,view_tickets:true,create_tickets:true,edit_tickets:true,view_knowledge:true,view_vacations:true,request_vacations:true},
    qa:{view_dashboard:true,view_tickets:true,create_tickets:true,edit_tickets:true,qa_review:true,view_knowledge:true,view_vacations:true,request_vacations:true},
    consulta:{view_dashboard:true,view_tickets:true,view_knowledge:true},
  };
  return Boolean(defaults[base]?.[permission]);
}

Deno.serve(async(req:Request)=>{
  if(req.method==="OPTIONS")return new Response("ok",{headers:cors});
  try{
    const token=(req.headers.get("Authorization")??"").replace("Bearer ","");
    if(!token)return new Response(JSON.stringify({error:"Unauthorized"}),{status:401,headers:{...cors,"Content-Type":"application/json"}});
    const admin=createClient(Deno.env.get("SUPABASE_URL")!,Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,{auth:{autoRefreshToken:false,persistSession:false}});
    const {data:userData,error:userError}=await admin.auth.getUser(token);
    if(userError||!userData.user)throw new Error("Invalid session");
    if(!await jiraRequireMfa(token))throw new Error("Completa la autenticación en dos pasos");

    const body=await req.json();
    const email=String(body.email??"").trim().toLowerCase();
    const fullName=String(body.full_name??"").trim();
    const workspaceId=String(body.workspace_id??"");
    if(!email||!workspaceId)throw new Error("email and workspace_id are required");

    const {data:caller,error:callerError}=await admin.from("workspace_members")
      .select("role,role_id,active,permissions").eq("workspace_id",workspaceId).eq("user_id",userData.user.id).maybeSingle();
    if(callerError)throw callerError;
    const {data:callerRole}=caller?.role_id?await admin.from("workspace_roles").select("*").eq("id",caller.role_id).maybeSingle():{data:null};
    if(!caller?.active||!memberPermission(caller,callerRole,"manage_staff")){
      return new Response(JSON.stringify({error:"No tienes permiso para administrar Staff en este workspace."}),{status:403,headers:{...cors,"Content-Type":"application/json"}});
    }

    const normalized=legacyRole(String(body.role??"consulta"));
    let role:any=null;
    if(body.role_id){
      const {data,error}=await admin.from("workspace_roles").select("*").eq("id",String(body.role_id)).eq("workspace_id",workspaceId).eq("active",true).maybeSingle();
      if(error)throw error;role=data;
    }else{
      const {data,error}=await admin.from("workspace_roles").select("*").eq("workspace_id",workspaceId).eq("code",normalized.code).eq("active",true).maybeSingle();
      if(error)throw error;role=data;
    }
    if(!role)throw new Error("El rol seleccionado no existe en este workspace.");
    if((role.code==="superadmin"||role.base_role==="superadmin")&&caller.role!=="superadmin"){
      return new Response(JSON.stringify({error:"Solo un Superadmin puede otorgar Superadmin."}),{status:403,headers:{...cors,"Content-Type":"application/json"}});
    }

    const rawPermissions=role.code==="superadmin"?{}:cleanOverrides((body.permissions??{}) as Record<string,unknown>,normalized.extra); const overrides=role.code==="helpdesk_requester"?Object.fromEntries(Object.entries(rawPermissions).filter(([k])=>["view_infrastructure","manage_infrastructure","infra_manage_services","infra_manage_payments","infra_manage_funds","infra_manage_requests","infra_reconcile_funds","infra_delete_services","infra_delete_payments","infra_delete_funds","infra_edit_payments","infra_edit_requests","infra_delete_requests","view_training","use_assistant_jira","manage_training_resources","manage_training_templates","view_training_report","view_knowledge","create_knowledge","edit_own_knowledge","publish_own_knowledge","edit_knowledge","delete_knowledge","view_partners","create_partners","edit_partners","delete_partners","manage_partner_inventory","add_partner_comments","delete_partner_comments","use_image_compressor"].includes(k))):rawPermissions;
    const roleDefaults:Record<string,boolean>={};
    for(const key of PERMISSIONS)roleDefaults[key]=memberPermission({role:role.base_role,permissions:{}},role,key);
    const effective={...roleDefaults,...overrides};
    const productPermissionKeys=["view_dashboard","view_tickets","create_tickets","edit_tickets","delete_tickets","manage_sprints","qa_review","manage_products","manage_ticket_fields"];
    const needsProducts=role.code!=="helpdesk_requester"&&(role.code==="superadmin"||productPermissionKeys.some(key=>Boolean(effective[key])));
    const requestedProductIds=Array.isArray(body.product_ids)?[...new Set(body.product_ids.map(String))]:[];
    const allProducts=role.code==="superadmin"?true:needsProducts?Boolean(body.all_products):false;
    const productIds=needsProducts?requestedProductIds:[];
    if(needsProducts&&!allProducts){
      if(!productIds.length)throw new Error("Selecciona al menos un producto para este rol.");
      const {data,error}=await admin.from("products").select("id").eq("workspace_id",workspaceId).in("id",productIds);
      if(error)throw error;
      if((data?.length??0)!==productIds.length)throw new Error("Uno o más productos no pertenecen a este workspace.");
    }
    const jobTitleId=body.job_title_id?String(body.job_title_id):null;
 const destinationId=body.destination_id?String(body.destination_id):null;
 for(const [table,id] of [["staff_job_titles",jobTitleId],["staff_destinations",destinationId]]){if(id){const {data,error}=await admin.from(table).select("id,active").eq("workspace_id",workspaceId).eq("id",id).maybeSingle();if(error)throw error;if(!data?.active)throw new Error("Puesto o destino inválido.");}}
 const redirectTo=safeRedirect(body.redirect_to);
    const authMode=body.auth_mode==="invite"?"invite":"password";
    const requestedPassword=String(body.password??"");
    if(authMode==="password"){const invalid=passwordError(requestedPassword);if(invalid)throw new Error(invalid.replace("La contraseña", "La contraseña inicial"));}
    let user=await findUserByEmail(admin,email);
    let invitationSent=false;
    let temporaryPassword:string|null=null;
    let inviteErrorMessage:string|null=null;
    const meta:any={workspace_id:workspaceId,role:role.base_role,role_id:role.id};
    if(fullName)meta.full_name=fullName;

    if(user&&authMode==="password")throw new Error("Este correo ya pertenece a un usuario. Para agregarlo al workspace usa Enviar invitación; la contraseña existente no se modifica desde Staff.");

    if(!user&&authMode==="password"){
      temporaryPassword=requestedPassword;
      const created=await admin.auth.admin.createUser({email,password:requestedPassword,email_confirm:true,user_metadata:meta});
      if(created.error)throw new Error("No se pudo crear el usuario: "+created.error.message);
      user=created.data.user;
    }else if(!user){
      const {data,error}=await admin.auth.admin.inviteUserByEmail(email,{redirectTo,data:meta});
      if(data?.user?.id){user=data.user;invitationSent=true;}
      if(error){
        inviteErrorMessage=error.message;
        user=await findUserByEmail(admin,email);
        if(!user){
          temporaryPassword=randomPassword();
          const created=await admin.auth.admin.createUser({email,password:temporaryPassword,email_confirm:true,user_metadata:meta});
          if(created.error)throw new Error("No se pudo crear el usuario: "+created.error.message);
          user=created.data.user;
        }
      }
    }

    if(!user?.id)throw new Error("No se pudo resolver el usuario.");
    const {data:profile}=await admin.from("profiles").select("full_name,email").eq("id",user.id).maybeSingle();
    await admin.from("profiles").update({email:user.email||email,full_name:fullName||profile?.full_name||null,updated_at:new Date().toISOString()}).eq("id",user.id);

    const routingDescription=String(body.helpdesk_routing_description??"").trim().slice(0,4000)||null;
    const autoAssign=Boolean(body.helpdesk_auto_assign_enabled)&&role.base_role!=="consulta"&&role.code!=="helpdesk_requester";
    const dailyRaw=body.helpdesk_daily_limit;
    const activeRaw=body.helpdesk_active_limit;
    const dailyLimit=dailyRaw===null||dailyRaw===undefined||dailyRaw===""?null:Number(dailyRaw);
    const activeLimit=activeRaw===null||activeRaw===undefined||activeRaw===""?null:Number(activeRaw);
    if(dailyLimit!==null&&(!Number.isInteger(dailyLimit)||dailyLimit<0||dailyLimit>500))throw new Error("El límite diario debe estar entre 0 y 500.");
    if(activeLimit!==null&&(!Number.isInteger(activeLimit)||activeLimit<0||activeLimit>500))throw new Error("El límite de tickets activos debe estar entre 0 y 500.");
    const overflowMode=["inherit","fallback","queue","next_available"].includes(String(body.helpdesk_overflow_mode||"inherit"))?String(body.helpdesk_overflow_mode||"inherit"):"inherit";
    const overflowUserId=body.helpdesk_overflow_user_id?String(body.helpdesk_overflow_user_id):null;
    if(autoAssign&&(!routingDescription||routingDescription.length<8))throw new Error("Para habilitar la autoasignación agrega una descripción clara de los temas que atiende este usuario.");
    if(overflowUserId===user.id)throw new Error("El responsable de respaldo debe ser una persona diferente.");
    if(overflowUserId){
      const {data:overflowMember,error:overflowError}=await admin.from("workspace_members").select("user_id,active").eq("workspace_id",workspaceId).eq("user_id",overflowUserId).maybeSingle();
      if(overflowError)throw overflowError;
      if(!overflowMember?.active)throw new Error("El responsable de respaldo no es un miembro activo de este workspace.");
    }

    const {data:existing}=await admin.from("workspace_members").select("role,role_id,job_title_id,destination_id").eq("workspace_id",workspaceId).eq("user_id",user.id).maybeSingle();
    if(existing?.role==="superadmin"&&caller.role!=="superadmin"){
      return new Response(JSON.stringify({error:"Solo un Superadmin puede modificar a otro Superadmin."}),{status:403,headers:{...cors,"Content-Type":"application/json"}});
    }

    const {error:memberError}=await admin.from("workspace_members").upsert({
      workspace_id:workspaceId,user_id:user.id,role:role.base_role,role_id:role.id,active:true,job_title_id:body.job_title_id===undefined?existing?.job_title_id??null:jobTitleId,destination_id:body.destination_id===undefined?existing?.destination_id??null:destinationId,
      all_products:allProducts,permissions:overrides,
      helpdesk_routing_description:routingDescription,
      helpdesk_auto_assign_enabled:autoAssign,
      helpdesk_daily_limit:dailyLimit,
      helpdesk_active_limit:activeLimit,
      helpdesk_overflow_mode:overflowMode,
      helpdesk_overflow_user_id:overflowUserId,
    },{onConflict:"workspace_id,user_id"});
    if(memberError)throw memberError;

    const {error:clearError}=await admin.from("workspace_member_products").delete().eq("workspace_id",workspaceId).eq("user_id",user.id);
    if(clearError)throw clearError;
    if(!allProducts&&productIds.length){
      const {error}=await admin.from("workspace_member_products").insert(productIds.map(product_id=>({workspace_id:workspaceId,user_id:user.id,product_id})));
      if(error)throw error;
    }

    await admin.from("workspace_invites").upsert({
      workspace_id:workspaceId,email,role:role.base_role,invited_by:userData.user.id,
      status:user.email_confirmed_at||temporaryPassword?"accepted":"pending",
      accepted_at:user.email_confirmed_at||temporaryPassword?new Date().toISOString():null,
    },{onConflict:"workspace_id,email"});

    return new Response(JSON.stringify({
      ok:true,user_id:user.id,role_id:role.id,role_code:role.code,
      invitation_sent:invitationSent,temporary_password:temporaryPassword,
      invite_warning:inviteErrorMessage,membership_active:true,
      status:user.email_confirmed_at||temporaryPassword?"accepted":"pending",
      credential_mode:temporaryPassword?"password":authMode,redirect_to:redirectTo,
    }),{headers:{...cors,"Content-Type":"application/json"}});
  }catch(error){
    const message=error instanceof Error?error.message:"Unknown error";
    console.error("invite-member:",message);
    return new Response(JSON.stringify({error:message}),{status:400,headers:{...cors,"Content-Type":"application/json"}});
  }
});

// v17.30.79: validate enrolled MFA through the same authenticated Data API guard.
async function jiraRequireMfa(token:string):Promise<boolean>{
 const url=Deno.env.get("SUPABASE_URL"),key=Deno.env.get("SUPABASE_ANON_KEY");
 if(!url||!key||!token)return false;
 try{const r=await fetch(url+"/rest/v1/rpc/jira_mfa_pre_request",{method:"POST",headers:{apikey:key,Authorization:"Bearer "+token,"Content-Type":"application/json"},body:"{}"});return r.ok;}catch{return false;}
}
