import {
  authenticatedStaff,
  clearSessionCookie,
  getAnonClient,
  logActivity,
  sendJson,
} from "../_lib/server.mjs";

export default async function handler(request, response) {
  if (request.method !== "POST") {
    sendJson(response, 405, { error: "Method not allowed" }, { Allow: "POST" });
    return;
  }

  try {
    const staff = await authenticatedStaff(request);
    if (staff) {
      const client = getAnonClient();
      await logActivity(client, {
        action: "LOGOUT",
        actorId: staff.id,
        actorLabel: staff.display_name || staff.email || staff.id,
        details: { role: staff.role },
        request,
      });
    }
  } catch (error) {
    console.error("Logout logging error:", error);
  }

  sendJson(response, 200, { success: true }, {
    "Set-Cookie": clearSessionCookie(request),
  });
}
