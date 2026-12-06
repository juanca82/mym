import { useEffect, useState } from "react";
import { supabase } from "../lib/supabase";
import type { UserProfile } from "../types/database";

export function useUser() {
  const [user, setUser] = useState<UserProfile | null>(null); 
  const [loading, setLoading] = useState(true);

  // Función para obtener el perfil del usuario desde Supabase
  async function fetchUserProfile(userId: string): Promise<UserProfile | null> {
    const { data, error } = await supabase
      .from("user_profiles")
      .select("id, email, role, full_name, avatar_url, created_at, updated_at")
      .eq("id", userId)
      .single();

    if (error) {
      console.error("❌ Error al obtener perfil:", error);
      return null;
    }

    return data;
  }

  useEffect(() => {
    async function getUser() {
      setLoading(true);
      try {
        // Obtener el usuario autenticado
        const { data: { user }, error } = await supabase.auth.getUser();
        
        if (error) {
          console.error("❌ Error obteniendo usuario autenticado:", error);
          setUser(null);
          setLoading(false);
          return;
        }


        // Si hay usuario, obtener su perfil
        if (user) {
          const profile = await fetchUserProfile(user.id);
          setUser(profile);
        } else {
          setUser(null);
        }
      } catch (err) {
        console.error("❌ Error en getUser:", err);
        setUser(null);
      } finally {
        setLoading(false);
      }
    }

    getUser();

    // Suscribirse a cambios en la autenticación
    // Nota: el callback NO debe ser async ni hacer await de otras llamadas a Supabase
    // (puede bloquear el cliente, típicamente al volver a la pestaña tras inactividad).
    const { data: authListener } = supabase.auth.onAuthStateChange((event, session) => {
      // Los refrescos de token (tras inactividad / al reenfocar la pestaña) no cambian el perfil:
      // no mostramos "Cargando..." ni desmontamos la página.
      if (event === "TOKEN_REFRESHED" || event === "INITIAL_SESSION") return;

      if (!session?.user) {
        setUser(null);
        setLoading(false);
        return;
      }

      const userId = session.user.id;
      setTimeout(async () => {
        try {
          const profile = await fetchUserProfile(userId);
          setUser(profile);
        } catch (err) {
          console.error("❌ Error en authListener:", err);
          setUser(null);
        } finally {
          setLoading(false);
        }
      }, 0);
    });

    // Cleanup para evitar fugas de memoria
    return () => {
      authListener?.subscription?.unsubscribe();
    };
  }, []);

  return { user, loading };
}