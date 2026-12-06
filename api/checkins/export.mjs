import ExcelJS from "exceljs";
import { logActivity, sendJson, withAuthenticatedStaff } from "../_lib/server.mjs";

const PAGE_SIZE = 1000;
const GROUP_COUNT = 30;
const PHOTO_BUCKET = "checkin-photos";
const PHOTO_DOWNLOAD_CONCURRENCY = 8;

function detectImageExtension(photoPath, contentType = "") {
  const normalizedType = String(contentType).toLowerCase();
  const normalizedPath = String(photoPath || "").toLowerCase();
  if (normalizedType.includes("png") || normalizedPath.endsWith(".png")) return "png";
  if (normalizedType.includes("gif") || normalizedPath.endsWith(".gif")) return "gif";
  return "jpeg";
}

async function downloadCheckinPhotos(client, checkins) {
  const photoMap = new Map();
  const items = checkins.filter((item) => typeof item.photo_path === "string" && item.photo_path.trim() !== "");
  if (items.length === 0) return photoMap;

  let cursor = 0;
  async function worker() {
    while (cursor < items.length) {
      const index = cursor++;
      const item = items[index];
      try {
        const { data, error } = await client.storage
          .from(PHOTO_BUCKET)
          .download(item.photo_path);
        if (error || !data) continue;
        const arrayBuffer = await data.arrayBuffer();
        const buffer = Buffer.from(arrayBuffer);
        if (buffer.length === 0) continue;
        photoMap.set(item.id, {
          buffer,
          extension: detectImageExtension(item.photo_path, data.type),
        });
      } catch (err) {
        console.error(`Failed to download photo for checkin ${item.id}:`, err);
      }
    }
  }

  const workerCount = Math.min(PHOTO_DOWNLOAD_CONCURRENCY, items.length);
  await Promise.all(Array.from({ length: workerCount }, () => worker()));
  return photoMap;
}

function formatThaiDateTime(value) {
  if (!value) return "";
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return String(value);
  return new Intl.DateTimeFormat("th-TH", {
    dateStyle: "medium",
    timeStyle: "medium",
    timeZone: "Asia/Bangkok",
  }).format(date);
}

function formatSlot(slotText) {
  const value = String(slotText || "").trim();
  if (!value) return "";
  return value.endsWith("น.") ? value : `${value} น.`;
}

function styleHeaderRow(worksheet) {
  const headerRow = worksheet.getRow(1);
  headerRow.font = { bold: true, color: { argb: "FFFFFFFF" } };
  headerRow.fill = {
    type: "pattern",
    pattern: "solid",
    fgColor: { argb: "FF6B2C91" },
  };
  headerRow.alignment = { vertical: "middle", horizontal: "left" };
  headerRow.height = 24;
  worksheet.views = [{ state: "frozen", ySplit: 1 }];
}

export async function buildCheckinsWorkbook(registrations, checkins, photoMap = new Map()) {
  const workbook = new ExcelJS.Workbook();
  workbook.creator = "ITPC Registration System";
  workbook.created = new Date();

  const regById = new Map(registrations.map((reg) => [reg.id, reg]));
  const checkinByRegId = new Map(checkins.map((c) => [c.registration_id, c]));

  // Sheet 1: Checked-in applicants (ordered by checked_in_at desc)
  const checkedInSheet = workbook.addWorksheet("ลงทะเบียนแล้ว");
  checkedInSheet.columns = [
    { header: "ลำดับ", key: "seq", width: 8 },
    { header: "รหัสรับสมัคร", key: "application_code", width: 16 },
    { header: "คำนำหน้า", key: "title", width: 12 },
    { header: "ชื่อ", key: "first_name", width: 20 },
    { header: "นามสกุล", key: "last_name", width: 22 },
    { header: "ชื่อเล่น", key: "nickname", width: 14 },
    { header: "เบอร์ผู้ปกครอง", key: "parent_phone", width: 18 },
    { header: "กลุ่ม", key: "group_number", width: 10 },
    { header: "รอบเวลา", key: "slot_text", width: 20 },
    { header: "เวลาลงทะเบียน", key: "checked_in_at", width: 24 },
    { header: "เจ้าหน้าที่ผู้ลงทะเบียน", key: "staff_label", width: 24 },
    { header: "หมายเหตุ", key: "note", width: 30 },
    { header: "รูปยืนยัน", key: "photo", width: 20 },
  ];

  const sortedCheckins = [...checkins].sort(
    (a, b) => new Date(b.checked_in_at).getTime() - new Date(a.checked_in_at).getTime(),
  );

  let seq = 0;
  for (const checkin of sortedCheckins) {
    const reg = regById.get(checkin.registration_id);
    if (!reg) continue;
    seq += 1;
    const photoData = photoMap.get(checkin.id);
    const row = checkedInSheet.addRow({
      seq,
      application_code: reg.application_code || "",
      title: reg.title || "",
      first_name: reg.first_name || "",
      last_name: reg.last_name || "",
      nickname: reg.nickname || "",
      parent_phone: reg.parent_phone || "",
      group_number: reg.group_number ?? "",
      slot_text: formatSlot(reg.slot_text),
      checked_in_at: formatThaiDateTime(checkin.checked_in_at),
      staff_label: checkin.staff_label || "",
      note: checkin.note || "",
      photo: !photoData && checkin.photo_path ? "ไม่พบไฟล์รูป" : "",
    });
    row.alignment = { vertical: "middle" };

    if (photoData) {
      row.height = 82;
      const imageId = workbook.addImage({
        buffer: photoData.buffer,
        extension: photoData.extension,
      });
      checkedInSheet.addImage(imageId, {
        tl: { col: 12.12, row: row.number - 1 + 0.08 },
        ext: { width: 120, height: 90 },
        editAs: "oneCell",
      });
    }
  }
  styleHeaderRow(checkedInSheet);

  // Sheet 2: All applicants with check-in status
  const allSheet = workbook.addWorksheet("ผู้สมัครทั้งหมด");
  allSheet.columns = [
    { header: "ลำดับ", key: "seq", width: 8 },
    { header: "รหัสรับสมัคร", key: "application_code", width: 16 },
    { header: "คำนำหน้า", key: "title", width: 12 },
    { header: "ชื่อ", key: "first_name", width: 20 },
    { header: "นามสกุล", key: "last_name", width: 22 },
    { header: "ชื่อเล่น", key: "nickname", width: 14 },
    { header: "เบอร์ผู้ปกครอง", key: "parent_phone", width: 18 },
    { header: "กลุ่ม", key: "group_number", width: 10 },
    { header: "รอบเวลา", key: "slot_text", width: 20 },
    { header: "สถานะลงทะเบียน", key: "status", width: 18 },
    { header: "เวลาลงทะเบียน", key: "checked_in_at", width: 24 },
    { header: "เจ้าหน้าที่ผู้ลงทะเบียน", key: "staff_label", width: 24 },
    { header: "หมายเหตุ", key: "note", width: 30 },
  ];

  registrations.forEach((reg, index) => {
    const checkin = checkinByRegId.get(reg.id);
    allSheet.addRow({
      seq: index + 1,
      application_code: reg.application_code || "",
      title: reg.title || "",
      first_name: reg.first_name || "",
      last_name: reg.last_name || "",
      nickname: reg.nickname || "",
      parent_phone: reg.parent_phone || "",
      group_number: reg.group_number ?? "",
      slot_text: formatSlot(reg.slot_text),
      status: checkin ? "ลงทะเบียนแล้ว" : "ยังไม่ลงทะเบียน",
      checked_in_at: checkin ? formatThaiDateTime(checkin.checked_in_at) : "",
      staff_label: checkin?.staff_label || "",
      note: checkin?.note || "",
    });
  });
  styleHeaderRow(allSheet);

  // Sheet 3: Group summary
  const summarySheet = workbook.addWorksheet("สรุปรายกลุ่ม");
  summarySheet.columns = [
    { header: "กลุ่มที่", key: "group_number", width: 12 },
    { header: "รอบเวลา", key: "slot_text", width: 22 },
    { header: "ผู้สมัครทั้งหมด (คน)", key: "total", width: 20 },
    { header: "ลงทะเบียนแล้ว (คน)", key: "checked_in", width: 20 },
    { header: "ยังไม่ลงทะเบียน (คน)", key: "pending", width: 22 },
    { header: "ร้อยละ (%)", key: "percent", width: 14 },
  ];

  const groups = Array.from({ length: GROUP_COUNT }, (_, idx) => ({
    group_number: idx + 1,
    slot_text: "",
    total: 0,
    checked_in: 0,
  }));
  const groupMap = new Map(groups.map((g) => [g.group_number, g]));

  for (const reg of registrations) {
    const g = groupMap.get(reg.group_number);
    if (!g) continue;
    g.total += 1;
    if (!g.slot_text && reg.slot_text) {
      g.slot_text = formatSlot(reg.slot_text);
    }
    if (checkinByRegId.has(reg.id)) {
      g.checked_in += 1;
    }
  }

  let grandTotal = 0;
  let grandCheckedIn = 0;
  for (const g of groups) {
    if (g.total === 0) continue;
    grandTotal += g.total;
    grandCheckedIn += g.checked_in;
    const pending = g.total - g.checked_in;
    const percent = g.total > 0 ? Math.round((g.checked_in / g.total) * 1000) / 10 : 0;
    summarySheet.addRow({
      group_number: g.group_number,
      slot_text: g.slot_text,
      total: g.total,
      checked_in: g.checked_in,
      pending,
      percent,
    });
  }

  const grandPending = grandTotal - grandCheckedIn;
  const grandPercent = grandTotal > 0 ? Math.round((grandCheckedIn / grandTotal) * 1000) / 10 : 0;
  const totalRow = summarySheet.addRow({
    group_number: "รวมทั้งหมด",
    slot_text: "",
    total: grandTotal,
    checked_in: grandCheckedIn,
    pending: grandPending,
    percent: grandPercent,
  });
  totalRow.font = { bold: true };
  styleHeaderRow(summarySheet);

  return workbook;
}

export default async function handler(request, response) {
  if (request.method !== "GET") {
    sendJson(response, 405, { error: "Method not allowed" }, { Allow: "GET" });
    return;
  }

  await withAuthenticatedStaff(request, response, async (staff, client) => {
    if (staff.role !== "admin" && staff.role !== "superadmin") {
      sendJson(response, 403, { error: "เฉพาะแอดมินเท่านั้นที่ส่งออกข้อมูลการลงทะเบียนได้" });
      return;
    }

    const applicationYear =
      new URL(request.url, "http://localhost").searchParams.get("application_year") || "";
    if (!/^[1-9]\d{3}$/.test(applicationYear)) {
      sendJson(response, 400, { error: "กรุณาเลือกปีการศึกษาให้ถูกต้อง" });
      return;
    }

    const registrations = [];
    for (let offset = 0; ; offset += PAGE_SIZE) {
      const { data, error } = await client
        .from("itpc_register_registrations")
        .select(
          "id, application_code, application_year, title, first_name, last_name, nickname, parent_phone, group_number, slot_text",
        )
        .eq("application_year", applicationYear)
        .order("group_number", { ascending: true })
        .order("application_code", { ascending: true })
        .range(offset, offset + PAGE_SIZE - 1);
      if (error) throw error;
      registrations.push(...(data || []));
      if (!data || data.length < PAGE_SIZE) break;
    }

    const checkins = [];
    for (let offset = 0; ; offset += PAGE_SIZE) {
      const { data, error } = await client
        .from("itpc_register_checkins")
        .select(
          "id, registration_id, photo_path, checked_in_at, staff_label, note, itpc_register_registrations!inner(application_year)",
        )
        .eq("itpc_register_registrations.application_year", applicationYear)
        .is("voided_at", null)
        .order("checked_in_at", { ascending: false })
        .range(offset, offset + PAGE_SIZE - 1);
      if (error) throw error;
      checkins.push(...(data || []));
      if (!data || data.length < PAGE_SIZE) break;
    }

    const photoMap = await downloadCheckinPhotos(client, checkins);
    const workbook = await buildCheckinsWorkbook(registrations, checkins, photoMap);
    const buffer = await workbook.xlsx.writeBuffer();

    await logActivity(client, {
      action: "EXPORT_CHECKINS_EXCEL",
      actorId: staff.id,
      actorLabel: staff.display_name || staff.email || staff.id,
      details: {
        application_year: applicationYear,
        total_registrations: registrations.length,
        total_checkins: checkins.length,
        embedded_photos: photoMap.size,
      },
      request,
    });

    response.statusCode = 200;
    response.setHeader(
      "Content-Type",
      "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    );
    response.setHeader(
      "Content-Disposition",
      `attachment; filename="checkins-${applicationYear}.xlsx"`,
    );
    response.setHeader("Cache-Control", "no-store");
    response.end(Buffer.from(buffer));
  });
}
