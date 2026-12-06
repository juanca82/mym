// Edge Function: crea usuarios desde el panel de admin.
// Se ejecuta en el servidor con la service_role key (nunca expuesta al navegador)
// y solo la puede usar un usuario con rol "admin".
//
// Desplegar:  supabase functions deploy create-user
import { createClient } from "jsr:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const ROLES = ["admin", "manager", "supervisor", "worker"] as const;

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Método no permitido" }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const admin = createClient(supabaseUrl, serviceKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  // 1. ¿Quién llama? Debe ser un admin con sesión válida.
  const token = req.headers.get("Authorization")?.replace("Bearer ", "");
  if (!token) return json({ error: "No autenticado" }, 401);

  const { data: caller, error: callerError } = await admin.auth.getUser(token);
  if (callerError || !caller.user) return json({ error: "Sesión no válida" }, 401);

  const { data: callerProfile } = await admin
    .from("user_profiles")
    .select("role")
    .eq("id", caller.user.id)
    .single();
  if (callerProfile?.role !== "admin") return json({ error: "Solo un administrador puede crear usuarios" }, 403);

  // 2. Validar datos
  let body: { email?: string; password?: string; full_name?: string; role?: string };
  try {
    body = await req.json();
  } catch {
    return json({ error: "JSON no válido" }, 400);
  }
  const email = body.email?.trim().toLowerCase();
  const password = body.password ?? "";
  const fullName = body.full_name?.trim() || null;
  const role = body.role ?? "worker";

  if (!email || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return json({ error: "Email no válido" }, 400);
  if (password.length < 8) return json({ error: "La contraseña debe tener al menos 8 caracteres" }, 400);
  if (!ROLES.includes(role as (typeof ROLES)[number])) return json({ error: "Rol no válido" }, 400);

  // 3. Crear usuario de Auth (confirmado) y su perfil
  const { data: created, error: createError } = await admin.auth.admin.createUser({
    email,
    password,
    email_confirm: true,
    user_metadata: { full_name: fullName },
  });
  if (createError || !created.user) {
    return json({ error: createError?.message ?? "No se pudo crear el usuario" }, 400);
  }

  const { error: profileError } = await admin
    .from("user_profiles")
    .upsert({ id: created.user.id, email, full_name: fullName, role });

  if (profileError) {
    await admin.auth.admin.deleteUser(created.user.id); // no dejar usuarios a medias
    return json({ error: profileError.message }, 400);
  }

  return json({ id: created.user.id, email, role });
});
