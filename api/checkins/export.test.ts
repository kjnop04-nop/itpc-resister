import ExcelJS from "exceljs";
import { describe, expect, it } from "vitest";
import exportHandler, { buildCheckinsWorkbook } from "./export.mjs";

function createResponse() {
  return {
    statusCode: 0,
    headers: {} as Record<string, string>,
    body: "",
    setHeader(name: string, value: string) {
      this.headers[name] = value;
    },
    end(body: string) {
      this.body = body;
    },
  };
}

describe("checkins Excel export endpoint", () => {
  it("rejects non-GET requests", async () => {
    const response = createResponse();
    await exportHandler({ method: "POST" }, response);
    expect(response.statusCode).toBe(405);
  });

  it("builds workbook with checked-in, all registrations, and group summary sheets", async () => {
    const registrations = [
      {
        id: "reg-1",
        application_code: "A001",
        application_year: "2568",
        title: "ด.ช.",
        first_name: "สมชาย",
        last_name: "ใจดี",
        nickname: "ชาย",
        parent_phone: "0812345678",
        group_number: 1,
        slot_text: "08.30 - 09.30 น.",
      },
      {
        id: "reg-2",
        application_code: "A002",
        application_year: "2568",
        title: "ด.ญ.",
        first_name: "สมหญิง",
        last_name: "ใจงาม",
        nickname: "หญิง",
        parent_phone: "0898765432",
        group_number: 1,
        slot_text: "08.30 - 09.30",
      },
    ];
    const checkins = [
      {
        id: "chk-1",
        registration_id: "reg-1",
        photo_path: "staff/reg-1/photo.png",
        checked_in_at: "2026-11-30T01:30:00.000Z",
        staff_label: "แอดมิน",
        note: "มาพร้อมผู้ปกครอง",
      },
    ];

    // 1x1 transparent PNG
    const samplePng = Buffer.from(
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=",
      "base64",
    );
    const photoMap = new Map([
      ["chk-1", { buffer: samplePng, extension: "png" as const }],
    ]);

    const workbook = await buildCheckinsWorkbook(registrations, checkins, photoMap);
    const buffer = await workbook.xlsx.writeBuffer();

    const parsed = new ExcelJS.Workbook();
    await parsed.xlsx.load(buffer);

    expect(parsed.worksheets.map((ws) => ws.name)).toEqual([
      "ลงทะเบียนแล้ว",
      "ผู้สมัครทั้งหมด",
      "สรุปรายกลุ่ม",
    ]);

    const checkedInSheet = parsed.getWorksheet("ลงทะเบียนแล้ว");
    expect(checkedInSheet?.rowCount).toBe(2);
    expect(checkedInSheet?.getRow(2).getCell(2).value).toBe("A001");
    expect(checkedInSheet?.getRow(2).getCell(11).value).toBe("แอดมิน");
    expect(checkedInSheet?.getImages().length).toBe(1);

    const allSheet = parsed.getWorksheet("ผู้สมัครทั้งหมด");
    expect(allSheet?.rowCount).toBe(3);
    expect(allSheet?.getRow(2).getCell(10).value).toBe("ลงทะเบียนแล้ว");
    expect(allSheet?.getRow(3).getCell(10).value).toBe("ยังไม่ลงทะเบียน");
    expect(allSheet?.getRow(3).getCell(9).value).toBe("08.30 - 09.30 น.");

    const summarySheet = parsed.getWorksheet("สรุปรายกลุ่ม");
    expect(summarySheet?.rowCount).toBe(3); // Header + Group 1 + Total
    expect(summarySheet?.getRow(2).getCell(3).value).toBe(2);
    expect(summarySheet?.getRow(2).getCell(4).value).toBe(1);
    expect(summarySheet?.getRow(2).getCell(5).value).toBe(1);
    expect(summarySheet?.getRow(2).getCell(6).value).toBe(50);
  });
});
