USE [MaterialVer03];
GO
/* ============================================================================
   Fix Linked Server [10.16.2.9] cho Mate_Calc_Daily_Part_Resin_Quota
   - Thay OBJECT_ID([DB_MACHINE]...) / OBJECT_ID([DB01_MCHLOG]...) bằng
     truy vấn [10.16.2.9].[DB_MACHINE].[sys].[tables] & [10.16.2.9].[DB01_MCHLOG].[sys].[tables]
   - Trên Prod (10.16.1.61 -> 10.16.2.9): đẩy truy vấn #LiveMachine thực thi trực tiếp
     qua RPC Out trên [10.16.2.9] (~9x nhanh hơn); tự fallback 4-part name nếu chưa bật RPC Out.
   - Trên máy Local test (10.16.2.9 -> localhost): tự tránh loopback INSERT..EXEC để không bị
     lỗi PDO_SQLSRV 'Transaction context in use by another session'.
   - Dùng dbo. thay cho [Material].[dbo]. để chạy đồng nhất trên cả Prod (Material) và Local (MaterialProd).
   ============================================================================ */
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO

/* =========================================================================================
   Author      : Antigravity Engineering
   Procedure   : dbo.[Mate_Calc_Daily_Part_Resin_Quota]
   Description : Tính toán định mức khối lượng nhựa (kg) được phép xuất kho trong ngày sản xuất
                 (08:00 sáng @Ngay -> 08:00 sáng @Ngay + 1) theo cặp (Tên máy @May, Mã sản phẩm @PartNo)
                 hoặc tổng hợp toàn nhà máy khi @May IS NULL, với biên độ +-15%.

                 Kết hợp 4 nguồn dữ liệu:
                 1. [QUALITY_CONTROL_SYS_3_0].[dbo].[PLAN_DailyProduction] (Kế hoạch 12 khung 2h)
                 2. [QUALITY_CONTROL_SYS_3_0].[dbo].[PLAN_Dandory]         (Giờ thay khuôn chính xác, status <> 1)
                 3. [DB_MACHINE] (SM01_MACHINE -> <IP>_MCHSTS, <IP>_SHOT) &
                    [DB01_MCHLOG] (SM01_MACHINE -> SM07_<MMMM>ICND, LG09_<MMMM>SHOT)
                    để nhận diện Tên máy chuẩn + Part đang chạy thực tế trên 40 máy đúc (JSW + Sumitomo)
                 4. dbo.[material_master]                     (Định mức g/pcs & cavity)

   Formula     :
                 PlannedShots = (RunHours * 3600.0) / EffCT
                 PlannedPcs   = PlannedShots * EffCavity
                 CalculatedKg = (PlannedPcs * EffTotalPartWeightGr) / 1000.0
                 MinAllowedKg = CalculatedKg * (1 - @TolerancePct / 100.0)   [mặc định -15%]
                 MaxAllowedKg = CalculatedKg * (1 + @TolerancePct / 100.0)   [mặc định +15%]
                 (Không cộng nhựa purge theo quy tắc nghiệp vụ đã chốt)

   Examples    :
                 -- 1. Kiểm tra định mức +-15% cho 1 Part chạy trên 1 Máy cụ thể (chấp nhận cả 'C04', 'c4', 'C04 650T'):
                 EXEC dbo.[Mate_Calc_Daily_Part_Resin_Quota]
                      @PartNo    = N'QC7-8541',
                      @May       = N'C04 650T',
                      @Ngay      = '2026-11-21',
                      @RequestKg = 1150.00;

                 -- 2. Xem tất cả các Part chạy trên 1 máy trong ngày hôm nay:
                 EXEC dbo.[Mate_Calc_Daily_Part_Resin_Quota]
                      @May = N'A01 350T';

                 -- 3. Xem tổng định mức của 1 Part trên TẤT CẢ các máy đang chạy Part đó (@May = NULL):
                 EXEC dbo.[Mate_Calc_Daily_Part_Resin_Quota]
                      @PartNo = N'QC7-8541',
                      @Ngay   = '2026-11-21';
   ========================================================================================= */
CREATE OR ALTER PROCEDURE [dbo].[Mate_Calc_Daily_Part_Resin_Quota]
    @PartNo         nvarchar(50)  = NULL,   -- Mã Part (VD: N'QC7-8541' hoặc N'QC7-8541-V4'); NULL = tất cả Part
    @May            nvarchar(100) = NULL,   -- Tên máy / Mã máy (VD: N'C04', N'C04 650T', N'A1-350T', N'10.0.75.26', N'C01,C02'); NULL = tất cả máy
    @Ngay           date          = NULL,   -- Ngày kế hoạch SX (NULL = tự tính theo mốc ca 08:00 hiện tại)
    @RequestKg      decimal(12,2) = NULL,   -- Số kg nhựa xin lấy thêm lần này để kiểm tra giới hạn lũy kế +15% (NULL = chỉ tra cứu định mức & đã lấy)
    @TolerancePct   decimal(5,2)  = 15.00,  -- Biên độ cho phép xuất kho (mặc định +-15.00%)
    @IncludeDetail  bit           = 0,      -- 0 = Mặc định chỉ trả 1 bảng kết quả gọn gàng; 1 = Trả thêm bảng phụ chi tiết (máy / khung giờ)
    @Now            datetime      = NULL,   -- Thời điểm tham chiếu kiểm tra máy thực tế (NULL = GETDATE())
    @ID_In          varchar(100)  = NULL,   -- Mã Pallet (Mate_Stock.ID / Mate_Store_In_New.ID) cần kiểm tra tồn kho, đúng loại nhựa & cảnh báo FIFO
    @Tank           varchar(100)  = NULL    -- Mã Tank (Mate_Info_Tank.Tank): tự tính khối lượng nhựa trong Tank/Dryer khi @RequestKg IS NULL
AS
BEGIN
    SET NOCOUNT ON;

    IF @Now IS NULL
        SET @Now = GETDATE();

    IF @TolerancePct IS NULL OR @TolerancePct < 0
        SET @TolerancePct = 15.00;
    ELSE IF @TolerancePct > 100.00
        SET @TolerancePct = 100.00;

    -- Ngày sản xuất nhà máy bắt đầu từ 08:00 sáng @Ngay đến 08:00 sáng hôm sau (@Ngay + 1)
    IF @Ngay IS NULL
        SET @Ngay = CAST(CASE WHEN DATEPART(HOUR, @Now) < 8 THEN DATEADD(DAY, -1, @Now) ELSE @Now END AS date);

    DECLARE @DayStart   datetime = DATEADD(HOUR, 8, CAST(@Ngay AS datetime));
    DECLARE @DayEnd     datetime = DATEADD(DAY, 1, @DayStart);
    DECLARE @CutoffTime datetime = CASE
        WHEN @Now >= @DayStart AND @Now <= @DayEnd THEN @Now
        WHEN @Now < @DayStart THEN @Now
        ELSE @DayEnd
    END;

    -- =====================================================================================
    -- 0A. Đọc kế hoạch ngày PLAN_DailyProduction & lịch thay khuôn PLAN_Dandory ĐÚNG 1 LẦN
    --     (Tránh quét lặp bảng PLAN_DailyProduction ~1.67M dòng 2 lần!)
    -- =====================================================================================
    IF OBJECT_ID('tempdb..#DpSlots') IS NOT NULL DROP TABLE #DpSlots;

    CREATE TABLE #DpSlots (
        MachineCode nvarchar(20)  NOT NULL,
        TimeSlot    nvarchar(20)  NOT NULL,
        SlotStart   datetime      NOT NULL,
        SlotEnd     datetime      NOT NULL,
        RawMasp     nvarchar(50)  NULL,
        Tensp       nvarchar(100) NULL,
        DpCT        decimal(10,2) NULL,
        PRIMARY KEY (MachineCode, SlotStart)
    );

    ;WITH RawDp AS (
        SELECT
            dp.id,
            CASE
                WHEN LEN(mc.RawMay) = 2 AND SUBSTRING(mc.RawMay, 2, 1) LIKE N'[0-9]'
                    THEN LEFT(mc.RawMay, 1) + N'0' + RIGHT(mc.RawMay, 1)
                ELSE mc.RawMay
            END AS MachineCode,
            LTRIM(RTRIM(ISNULL(dp.[Time], N''))) AS TimeSlot,
            CASE LTRIM(RTRIM(ISNULL(dp.[Time], N'')))
                WHEN N'8-10'  THEN  8 WHEN N'08-10' THEN  8
                WHEN N'10-12' THEN 10
                WHEN N'12-14' THEN 12
                WHEN N'14-16' THEN 14
                WHEN N'16-18' THEN 16
                WHEN N'18-20' THEN 18
                WHEN N'20-22' THEN 20
                WHEN N'22-24' THEN 22
                WHEN N'00-02' THEN 24 WHEN N'0-2'   THEN 24
                WHEN N'02-04' THEN 26 WHEN N'2-4'   THEN 26
                WHEN N'04-06' THEN 28 WHEN N'4-6'   THEN 28
                WHEN N'06-08' THEN 30 WHEN N'6-8'   THEN 30
                ELSE NULL
            END AS OffsetHours,
            CASE
                WHEN UPPER(LTRIM(RTRIM(ISNULL(dp.Masp, N'')))) IN (N'', N'0', N'O', N'NULL') THEN NULL
                ELSE UPPER(LTRIM(RTRIM(dp.Masp)))
            END AS RawMasp,
            NULLIF(LTRIM(RTRIM(ISNULL(dp.Tensp, N''))), N'') AS Tensp,
            CASE WHEN ISNULL(dp.CT, 0) > 0 THEN CAST(ROUND(dp.CT, 2) AS decimal(10,2)) ELSE NULL END AS DpCT
        FROM [QUALITY_CONTROL_SYS_3_0].[dbo].[PLAN_DailyProduction] dp WITH (NOLOCK)
        CROSS APPLY (SELECT RawMay = UPPER(LTRIM(RTRIM(ISNULL(dp.Machine, N''))))) mc
        WHERE dp.ngay = @Ngay
          AND mc.RawMay <> N''
    ),
    DedupDp AS (
        SELECT
            MachineCode,
            TimeSlot,
            DATEADD(HOUR, OffsetHours, CAST(@Ngay AS datetime)) AS SlotStart,
            DATEADD(HOUR, OffsetHours + 2, CAST(@Ngay AS datetime)) AS SlotEnd,
            RawMasp,
            Tensp,
            DpCT,
            ROW_NUMBER() OVER (PARTITION BY MachineCode, OffsetHours ORDER BY id DESC) AS rn
        FROM RawDp
        WHERE OffsetHours IS NOT NULL
    )
    INSERT INTO #DpSlots (MachineCode, TimeSlot, SlotStart, SlotEnd, RawMasp, Tensp, DpCT)
    SELECT MachineCode, TimeSlot, SlotStart, SlotEnd, RawMasp, Tensp, DpCT
    FROM DedupDp
    WHERE rn = 1;

    IF OBJECT_ID('tempdb..#DandoryEvents') IS NOT NULL DROP TABLE #DandoryEvents;

    CREATE TABLE #DandoryEvents (
        MachineCode    nvarchar(20)  NOT NULL,
        EventSeq       int           NOT NULL,
        EventCount     int           NOT NULL,
        DandoriId      int           NOT NULL,
        PlanChangeTime datetime      NOT NULL,
        RawMoldDown    nvarchar(50)  NULL,
        NameMoldDown   nvarchar(100) NULL,
        RawMoldUp      nvarchar(50)  NULL,
        NameMoldUp     nvarchar(100) NULL,
        DandoriStatus  int           NOT NULL,
        PRIMARY KEY (MachineCode, EventSeq)
    );

    ;WITH RawDan AS (
        SELECT
            d.id AS DandoriId,
            CASE
                WHEN LEN(mc.RawMay) = 2 AND SUBSTRING(mc.RawMay, 2, 1) LIKE N'[0-9]'
                    THEN LEFT(mc.RawMay, 1) + N'0' + RIGHT(mc.RawMay, 1)
                ELSE mc.RawMay
            END AS MachineCode,
            CASE
                WHEN UPPER(LTRIM(RTRIM(ISNULL(d.khuonha, N'')))) IN (N'', N'0', N'O', N'NULL') THEN NULL
                ELSE UPPER(LTRIM(RTRIM(d.khuonha)))
            END AS RawMoldDown,
            NULLIF(LTRIM(RTRIM(ISNULL(d.tenkhuonha, N''))), N'') AS NameMoldDown,
            CASE
                WHEN UPPER(LTRIM(RTRIM(ISNULL(d.khuonlap, N'')))) IN (N'', N'0', N'O', N'NULL') THEN NULL
                ELSE UPPER(LTRIM(RTRIM(d.khuonlap)))
            END AS RawMoldUp,
            NULLIF(LTRIM(RTRIM(ISNULL(d.tenkhuonlap, N''))), N'') AS NameMoldUp,
            ISNULL(d.stt, 99) AS stt,
            ISNULL(d.status, 0) AS DandoriStatus,
            DATEADD(
                MINUTE,
                tParsed.PlanHour * 60 + tParsed.PlanMinute,
                DATEADD(
                    DAY,
                    CASE WHEN tParsed.PlanHour BETWEEN 0 AND 7 THEN 1 ELSE 0 END,
                    CAST(d.ngay AS datetime)
                )
            ) AS RawChangeTime
        FROM [QUALITY_CONTROL_SYS_3_0].[dbo].[PLAN_Dandory] d WITH (NOLOCK)
        CROSS APPLY (SELECT RawMay = UPPER(LTRIM(RTRIM(ISNULL(d.may, N''))))) mc
        CROSS APPLY (
            SELECT
                ClockTxt = LTRIM(RTRIM(ISNULL(d.gioplan, N''))),
                SlotTxt  = LTRIM(RTRIM(ISNULL(d.khunggio, N'')))
        ) txt
        CROSS APPLY (
            SELECT RawTime = CASE
                WHEN txt.ClockTxt <> N'' AND CHARINDEX(N':', txt.ClockTxt) > 0 THEN txt.ClockTxt
                WHEN txt.ClockTxt <> N'' AND TRY_CAST(txt.ClockTxt AS float) BETWEEN 0 AND 23
                    THEN CAST(CAST(TRY_CAST(txt.ClockTxt AS float) AS int) AS nvarchar(10)) + N':00'
                WHEN txt.SlotTxt <> N'' AND CHARINDEX(N'-', txt.SlotTxt) > 1
                    THEN LEFT(txt.SlotTxt, CHARINDEX(N'-', txt.SlotTxt) - 1) + N':00'
                ELSE N'08:00'
            END
        ) tRaw
        CROSS APPLY (
            SELECT
                HourStr = LEFT(tRaw.RawTime, CHARINDEX(N':', tRaw.RawTime + N':') - 1),
                MinStr  = SUBSTRING(tRaw.RawTime, CHARINDEX(N':', tRaw.RawTime + N':') + 1, 2)
        ) tSplit
        CROSS APPLY (
            SELECT
                PlanHour   = CASE WHEN TRY_CAST(tSplit.HourStr AS int) BETWEEN 0 AND 23 THEN TRY_CAST(tSplit.HourStr AS int) ELSE 8 END,
                PlanMinute = CASE WHEN TRY_CAST(tSplit.MinStr AS int) BETWEEN 0 AND 59 THEN TRY_CAST(tSplit.MinStr AS int) ELSE 0 END
        ) tParsed
        WHERE d.ngay = @Ngay
          AND ISNULL(d.status, 0) <> 1
          AND mc.RawMay <> N''
          AND (
              UPPER(LTRIM(RTRIM(ISNULL(d.khuonha, N'')))) NOT IN (N'', N'0', N'O', N'NULL')
              OR UPPER(LTRIM(RTRIM(ISNULL(d.khuonlap, N'')))) NOT IN (N'', N'0', N'O', N'NULL')
          )
    ),
    ClampedDan AS (
        SELECT
            DandoriId,
            MachineCode,
            CASE
                WHEN RawChangeTime < @DayStart THEN @DayStart
                WHEN RawChangeTime > @DayEnd   THEN @DayEnd
                ELSE RawChangeTime
            END AS PlanChangeTime,
            RawMoldDown,
            NameMoldDown,
            RawMoldUp,
            NameMoldUp,
            stt,
            DandoriStatus,
            ROW_NUMBER() OVER (
                PARTITION BY MachineCode,
                CASE WHEN RawChangeTime < @DayStart THEN @DayStart WHEN RawChangeTime > @DayEnd THEN @DayEnd ELSE RawChangeTime END
                ORDER BY DandoriId DESC
            ) AS dup_rn
        FROM RawDan
    ),
    OrderedDan AS (
        SELECT
            MachineCode,
            ROW_NUMBER() OVER (PARTITION BY MachineCode ORDER BY PlanChangeTime ASC, stt ASC, DandoriId ASC) AS EventSeq,
            COUNT(*) OVER (PARTITION BY MachineCode) AS EventCount,
            DandoriId,
            PlanChangeTime,
            RawMoldDown,
            NameMoldDown,
            RawMoldUp,
            NameMoldUp,
            DandoriStatus
        FROM ClampedDan
        WHERE dup_rn = 1
    )
    INSERT INTO #DandoryEvents (MachineCode, EventSeq, EventCount, DandoriId, PlanChangeTime, RawMoldDown, NameMoldDown, RawMoldUp, NameMoldUp, DandoriStatus)
    SELECT MachineCode, EventSeq, EventCount, DandoriId, PlanChangeTime, RawMoldDown, NameMoldDown, RawMoldUp, NameMoldUp, DandoriStatus
    FROM OrderedDan;

    -- =====================================================================================
    -- 0. Xây dựng Danh mục Máy chuẩn (#MachineCatalog) từ DB_MACHINE & DB01_MCHLOG
    --    và chuẩn hóa tham số @May (hỗ trợ 'B01', 'b1', 'B01 550T', 'A1-350T', '10.0.75.39', 'C01,C02')
    -- =====================================================================================
    IF OBJECT_ID('tempdb..#MachineCatalog') IS NOT NULL DROP TABLE #MachineCatalog;

    CREATE TABLE #MachineCatalog (
        MachineCode nvarchar(20)  NOT NULL PRIMARY KEY,
        MachineName nvarchar(100) NOT NULL,
        Vendor      nvarchar(20)  NOT NULL,
        CleanIP     nvarchar(50)  NULL,
        SumiPadId   nvarchar(10)  NULL
    );

    -- Xác định chế độ truy vấn [10.16.2.9]:
    -- - Prod (10.16.1.61 -> 10.16.2.9): dùng OPENQUERY([10.16.2.9], ...) (nhanh ~0-5ms, không bao giờ kích hoạt MSDTC)
    -- - Local test (10.16.2.9 -> localhost & có DB_MACHINE tại chỗ): truy vấn trực tiếp local DB
    DECLARE @SrvPrefix nvarchar(50) = N'[10.16.2.9].';
    IF DB_ID(N'DB_MACHINE') IS NOT NULL
       AND EXISTS (
            SELECT 1 FROM sys.servers
            WHERE name = N'10.16.2.9'
              AND LOWER(ISNULL(data_source, N'')) IN (N'localhost', N'.', N'127.0.0.1', LOWER(@@SERVERNAME))
       )
        SET @SrvPrefix = N'';

    -- Máy JSW từ DB_MACHINE.dbo.SM01_MACHINE (VD: 'B01 550T' | '10.0.75.39') - SQL 2008 safe
    BEGIN TRY
        IF OBJECT_ID('tempdb..#RawJswCat') IS NOT NULL DROP TABLE #RawJswCat;
        CREATE TABLE #RawJswCat (FullName nvarchar(100), CleanIP nvarchar(50));

        DECLARE @SqlJswInner nvarchar(500) = N'SELECT LTRIM(RTRIM(MCH_Name)) AS FullName, LTRIM(RTRIM(MCH_IP)) AS CleanIP FROM [DB_MACHINE].[dbo].[SM01_MACHINE] WITH (NOLOCK) WHERE MCH_Name IS NOT NULL AND MCH_IP IS NOT NULL';
        DECLARE @SqlJswRun nvarchar(1000) = CASE
            WHEN @SrvPrefix = N'' THEN N'INSERT INTO #RawJswCat (FullName, CleanIP) ' + @SqlJswInner + N';'
            ELSE N'INSERT INTO #RawJswCat (FullName, CleanIP) SELECT FullName, CleanIP FROM OPENQUERY([10.16.2.9], ''' + REPLACE(@SqlJswInner, N'''', N'''''') + N''');'
        END;
        EXEC (@SqlJswRun);

        INSERT INTO #MachineCatalog (MachineCode, MachineName, Vendor, CleanIP, SumiPadId)
        SELECT
            mc.MachineCode,
            MAX(mc.FullName) AS MachineName,
            N'JSW' AS Vendor,
            MAX(mc.CleanIP) AS CleanIP,
            NULL AS SumiPadId
        FROM (
            SELECT
                CASE
                    WHEN LEN(tok.RawTok) = 2 AND SUBSTRING(tok.RawTok, 2, 1) LIKE N'[0-9]'
                        THEN LEFT(tok.RawTok, 1) + N'0' + RIGHT(tok.RawTok, 1)
                    ELSE tok.RawTok
                END AS MachineCode,
                m.FullName,
                m.CleanIP
            FROM #RawJswCat m
            CROSS APPLY (SELECT CleanName = UPPER(ISNULL(m.FullName, N''))) cn
            CROSS APPLY (
                SELECT RawTok = CASE
                    WHEN CHARINDEX(N' ', cn.CleanName) > 1 THEN LEFT(cn.CleanName, CHARINDEX(N' ', cn.CleanName) - 1)
                    ELSE cn.CleanName
                END
            ) tok
            WHERE m.FullName <> N'' AND m.CleanIP <> N''
        ) mc
        GROUP BY mc.MachineCode;
    END TRY
    BEGIN CATCH END CATCH;

    -- Máy Sumitomo từ DB01_MCHLOG.dbo.SM01_MACHINE (VD: 'A01 350T' | MCH_ID = 1 -> '0001') - SQL 2008 safe
    BEGIN TRY
        IF OBJECT_ID('tempdb..#RawSumiCat') IS NOT NULL DROP TABLE #RawSumiCat;
        CREATE TABLE #RawSumiCat (FullName nvarchar(100), MchId int);

        DECLARE @SqlSumiInner nvarchar(500) = N'SELECT LTRIM(RTRIM(MCH_NAME)) AS FullName, MCH_ID AS MchId FROM [DB01_MCHLOG].[dbo].[SM01_MACHINE] WITH (NOLOCK) WHERE MCH_EN = 1 AND MCH_NAME IS NOT NULL';
        DECLARE @SqlSumiRun nvarchar(1000) = CASE
            WHEN @SrvPrefix = N'' THEN N'INSERT INTO #RawSumiCat (FullName, MchId) ' + @SqlSumiInner + N';'
            ELSE N'INSERT INTO #RawSumiCat (FullName, MchId) SELECT FullName, MchId FROM OPENQUERY([10.16.2.9], ''' + REPLACE(@SqlSumiInner, N'''', N'''''') + N''');'
        END;
        EXEC (@SqlSumiRun);

        INSERT INTO #MachineCatalog (MachineCode, MachineName, Vendor, CleanIP, SumiPadId)
        SELECT
            mc.MachineCode,
            MAX(mc.FullName) AS MachineName,
            N'Sumitomo' AS Vendor,
            NULL AS CleanIP,
            MAX(mc.PadId) AS SumiPadId
        FROM (
            SELECT
                CASE
                    WHEN LEN(tok.RawTok) = 2 AND SUBSTRING(tok.RawTok, 2, 1) LIKE N'[0-9]'
                        THEN LEFT(tok.RawTok, 1) + N'0' + RIGHT(tok.RawTok, 1)
                    ELSE tok.RawTok
                END AS MachineCode,
                m.FullName,
                RIGHT(N'0000' + CAST(m.MchId AS nvarchar(10)), 4) AS PadId
            FROM #RawSumiCat m
            CROSS APPLY (SELECT CleanName = UPPER(ISNULL(m.FullName, N''))) cn
            CROSS APPLY (
                SELECT RawTok = CASE
                    WHEN CHARINDEX(N' ', cn.CleanName) > 1 THEN LEFT(cn.CleanName, CHARINDEX(N' ', cn.CleanName) - 1)
                    ELSE cn.CleanName
                END
            ) tok
            WHERE m.FullName <> N''
        ) mc
        WHERE NOT EXISTS (SELECT 1 FROM #MachineCatalog c WHERE c.MachineCode = mc.MachineCode)
        GROUP BY mc.MachineCode;
    END TRY
    BEGIN CATCH END CATCH;

    -- Bổ sung các mã máy phụ khác có trong kế hoạch ngày @Ngay từ #DpSlots & #DandoryEvents (0 ms, không quét lại bảng lớn!)
    INSERT INTO #MachineCatalog (MachineCode, MachineName, Vendor, CleanIP, SumiPadId)
    SELECT DISTINCT
        u.MachineCode,
        u.MachineCode AS MachineName,
        N'PLAN_ONLY' AS Vendor,
        NULL,
        NULL
    FROM (
        SELECT MachineCode FROM #DpSlots
        UNION
        SELECT MachineCode FROM #DandoryEvents
    ) u
    WHERE NOT EXISTS (SELECT 1 FROM #MachineCatalog c WHERE c.MachineCode = u.MachineCode);

    -- Giải mã tham số @May (chấp nhận 1 máy hoặc danh sách nhiều máy phân tách bằng ',' / ';')
    IF OBJECT_ID('tempdb..#RequestedMachines') IS NOT NULL DROP TABLE #RequestedMachines;

    CREATE TABLE #RequestedMachines (
        InputToken    nvarchar(100) NOT NULL,
        MachineCode   nvarchar(20)  NULL,
        MachineName   nvarchar(100) NULL,
        IsValid       bit           NOT NULL
    );

    DECLARE @RawMayInput      nvarchar(100) = NULLIF(LTRIM(RTRIM(ISNULL(@May, N''))), N'');
    DECLARE @HasMachineFilter bit           = CASE WHEN @RawMayInput IS NOT NULL THEN 1 ELSE 0 END;

    IF @HasMachineFilter = 1
    BEGIN
        DECLARE @WorkList nvarchar(200) = REPLACE(@RawMayInput, N';', N',') + N',';
        DECLARE @Pos      int           = CHARINDEX(N',', @WorkList);
        DECLARE @Tok      nvarchar(100);
        DECLARE @TokUpper nvarchar(100);
        DECLARE @Prefix   nvarchar(50);
        DECLARE @CutIdx   int;
        DECLARE @ResCode  nvarchar(20);
        DECLARE @ResName  nvarchar(100);

        WHILE @Pos > 0
        BEGIN
            SET @Tok = LTRIM(RTRIM(LEFT(@WorkList, @Pos - 1)));
            SET @WorkList = SUBSTRING(@WorkList, @Pos + 1, 200);
            SET @Pos = CHARINDEX(N',', @WorkList);

            IF @Tok <> N''
            BEGIN
                SET @TokUpper = UPPER(@Tok);
                SET @ResCode = NULL;
                SET @ResName = NULL;

                -- 1) Khớp trực tiếp theo MachineCode ('B01'), MachineName ('B01 550T'), hoặc IP ('10.0.75.39')
                SELECT TOP 1
                    @ResCode = c.MachineCode,
                    @ResName = c.MachineName
                FROM #MachineCatalog c
                WHERE UPPER(c.MachineCode) = @TokUpper
                   OR UPPER(c.MachineName) = @TokUpper
                   OR UPPER(ISNULL(c.CleanIP, N'')) = @TokUpper;

                -- 2) Tách mã đầu trước khoảng trắng / '-' / '_' / '(' (VD: 'B01 550T (JSW)', 'A1-350T', 'c4')
                IF @ResCode IS NULL
                BEGIN
                    SET @Prefix = REPLACE(REPLACE(REPLACE(@TokUpper, N'-', N' '), N'_', N' '), N'(', N' ');
                    SET @Prefix = LTRIM(RTRIM(@Prefix));
                    SET @CutIdx = CHARINDEX(N' ', @Prefix);
                    IF @CutIdx > 1
                        SET @Prefix = LEFT(@Prefix, @CutIdx - 1);

                    IF LEN(@Prefix) = 2 AND SUBSTRING(@Prefix, 1, 1) LIKE N'[A-Z]' AND SUBSTRING(@Prefix, 2, 1) LIKE N'[0-9]'
                        SET @Prefix = LEFT(@Prefix, 1) + N'0' + RIGHT(@Prefix, 1);

                    SELECT TOP 1
                        @ResCode = c.MachineCode,
                        @ResName = c.MachineName
                    FROM #MachineCatalog c
                    WHERE UPPER(c.MachineCode) = @Prefix;
                END;

                INSERT INTO #RequestedMachines (InputToken, MachineCode, MachineName, IsValid)
                VALUES (@Tok, @ResCode, @ResName, CASE WHEN @ResCode IS NOT NULL THEN 1 ELSE 0 END);
            END;
        END;
    END;

    DECLARE @ValidFilterMachineCount int = (SELECT COUNT(DISTINCT MachineCode) FROM #RequestedMachines WHERE IsValid = 1);

    -- Chuẩn hóa tham số lọc @PartNo (chấp nhận cả 'QC7-8541' hoặc 'QC7-8541-V4' hoặc 'QC7_8541')
    DECLARE @FilterPartNo nvarchar(50) = NULLIF(UPPER(LTRIM(RTRIM(ISNULL(@PartNo, N'')))), N'');
    IF @FilterPartNo IS NOT NULL
    BEGIN
        IF CHARINDEX(N' ', @FilterPartNo) > 0
            SET @FilterPartNo = LEFT(@FilterPartNo, CHARINDEX(N' ', @FilterPartNo) - 1);
        SET @FilterPartNo = REPLACE(REPLACE(REPLACE(@FilterPartNo, N'_', N'-'), N'.', N'-'), N'=', N'-');
        IF CHARINDEX(N'-', @FilterPartNo) = 5 AND LEN(@FilterPartNo) >= 8 AND LEFT(@FilterPartNo, 3) LIKE N'[A-Z][A-Z][0-9]'
            SET @FilterPartNo = LEFT(@FilterPartNo, 3) + N'-' + SUBSTRING(@FilterPartNo, 4, 1) + SUBSTRING(@FilterPartNo, 6, 3);
        ELSE IF SUBSTRING(@FilterPartNo, 4, 1) = N'-' AND LEN(@FilterPartNo) >= 8 AND LEFT(@FilterPartNo, 3) LIKE N'[A-Z][A-Z][0-9]'
            SET @FilterPartNo = LEFT(@FilterPartNo, 8);
    END;

    -- =====================================================================================
    -- 1. Chuẩn bị bảng Master định mức nhựa từ dbo.[material_master]
    -- =====================================================================================
    IF OBJECT_ID('tempdb..#MatMaster') IS NOT NULL DROP TABLE #MatMaster;

    CREATE TABLE #MatMaster (
        PartNo               nvarchar(50)   NOT NULL PRIMARY KEY,
        Short4               nvarchar(10)   NULL,
        Grade                nvarchar(50)   NULL,
        Color                nvarchar(50)   NULL,
        OrderCode            nvarchar(50)   NULL,
        AllApprovedMaterials nvarchar(400)  NULL,
        PartWeightGr         decimal(18,4)  NULL,
        RunnerWeightGr       decimal(18,4)  NULL,
        RunnerQty            int            NULL,
        CavityPerShot        int            NULL,
        TotalPartWeightGr    decimal(18,4)  NULL
    );

    ;WITH RankedMM AS (
        SELECT
            UPPER(LTRIM(RTRIM(mm.part_no))) AS PartNo,
            LTRIM(RTRIM(ISNULL(mm.grade, ''))) AS Grade,
            LTRIM(RTRIM(ISNULL(mm.color, ''))) AS Color,
            LTRIM(RTRIM(ISNULL(mm.order_code, ''))) AS OrderCode,
            mm.part_weight_gr,
            mm.runner_weight_gr,
            mm.runner_qty,
            mm.cavity_per_shot,
            mm.total_part_weight,
            ROW_NUMBER() OVER (
                PARTITION BY UPPER(LTRIM(RTRIM(mm.part_no)))
                ORDER BY
                    CASE WHEN ISNULL(mm.total_part_weight, 0) > 0 OR ISNULL(mm.part_weight_gr, 0) > 0 THEN 0 ELSE 1 END,
                    mm.id ASC
            ) AS rn
        FROM dbo.[material_master] mm WITH (NOLOCK)
        WHERE LTRIM(RTRIM(ISNULL(mm.part_no, ''))) <> ''
    )
    INSERT INTO #MatMaster (
        PartNo, Short4, Grade, Color, OrderCode, AllApprovedMaterials,
        PartWeightGr, RunnerWeightGr, RunnerQty, CavityPerShot, TotalPartWeightGr
    )
    SELECT
        r.PartNo,
        CASE WHEN LEN(r.PartNo) >= 4 THEN RIGHT(r.PartNo, 4) ELSE r.PartNo END AS Short4,
        NULLIF(r.Grade, N''),
        NULLIF(r.Color, N''),
        NULLIF(r.OrderCode, N''),
        STUFF((
            SELECT DISTINCT
                N'; ' + LTRIM(RTRIM(ISNULL(m2.grade, '')))
                + CASE WHEN LTRIM(RTRIM(ISNULL(m2.color, ''))) <> '' THEN N'/' + LTRIM(RTRIM(m2.color)) ELSE N'' END
                + CASE WHEN LTRIM(RTRIM(ISNULL(m2.order_code, ''))) <> '' THEN N' (' + LTRIM(RTRIM(m2.order_code)) + N')' ELSE N'' END
            FROM dbo.[material_master] m2 WITH (NOLOCK)
            WHERE UPPER(LTRIM(RTRIM(m2.part_no))) = r.PartNo
              AND LTRIM(RTRIM(ISNULL(m2.grade, ''))) NOT IN ('', '0', '#N/A')
            FOR XML PATH('')
        ), 1, 2, N'') AS AllApprovedMaterials,
        r.part_weight_gr,
        r.runner_weight_gr,
        r.runner_qty,
        r.cavity_per_shot,
        r.total_part_weight
    FROM RankedMM r
    WHERE r.rn = 1;

    IF @FilterPartNo IS NOT NULL AND LEN(@FilterPartNo) = 4
       AND NOT EXISTS (SELECT 1 FROM #MatMaster WHERE PartNo = @FilterPartNo)
       AND (SELECT COUNT(*) FROM #MatMaster WHERE Short4 = @FilterPartNo) = 1
    BEGIN
        SELECT @FilterPartNo = PartNo FROM #MatMaster WHERE Short4 = @FilterPartNo;
    END;

    -- =====================================================================================
    -- 1B. Danh sách tất cả mã nhựa hợp lệ cho từng PartNo (#PartApprovedResins)
    --     & Tồn kho Pallet thực tế (#StockPallets từ Mate_Stock JOIN Mate_Store_In_New)
    --     & Lịch sử nhựa đã cấp trong ngày (#TankHistoryToday từ Mate_His_Input_Tank)
    -- =====================================================================================
    IF OBJECT_ID('tempdb..#PartApprovedResins') IS NOT NULL DROP TABLE #PartApprovedResins;

    CREATE TABLE #PartApprovedResins (
        PartNo    nvarchar(50)  NOT NULL,
        OrderCode nvarchar(50)  NULL,
        NormGrade nvarchar(100) NOT NULL,
        NormColor nvarchar(100) NOT NULL
    );

    INSERT INTO #PartApprovedResins (PartNo, OrderCode, NormGrade, NormColor)
    SELECT DISTINCT
        UPPER(LTRIM(RTRIM(mm.part_no))) AS PartNo,
        NULLIF(UPPER(LTRIM(RTRIM(ISNULL(mm.order_code, '')))), N'') AS OrderCode,
        UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(mm.grade, ''))), N' ', N''), N'-', N'')) AS NormGrade,
        CASE
            WHEN UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(mm.color, ''))), N' ', N''), N'-', N'')) = N'0' THEN N''
            ELSE UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(mm.color, ''))), N' ', N''), N'-', N''))
        END AS NormColor
    FROM dbo.[material_master] mm WITH (NOLOCK)
    WHERE LTRIM(RTRIM(ISNULL(mm.part_no, ''))) <> '';

    IF OBJECT_ID('tempdb..#StockPallets') IS NOT NULL DROP TABLE #StockPallets;

    CREATE TABLE #StockPallets (
        PalletId      nvarchar(100) NOT NULL PRIMARY KEY,
        OrderCode     nvarchar(50)  NULL,
        Grade         nvarchar(100) NULL,
        ColorCode     nvarchar(100) NULL,
        NormGrade     nvarchar(100) NOT NULL,
        NormColor     nvarchar(100) NOT NULL,
        StockKg       decimal(12,2) NOT NULL,
        Location      nvarchar(50)  NULL,
        Fifo          int           NOT NULL,
        IsReadyOnRack bit           NOT NULL
    );

    INSERT INTO #StockPallets (
        PalletId, OrderCode, Grade, ColorCode, NormGrade, NormColor,
        StockKg, Location, Fifo, IsReadyOnRack
    )
    SELECT
        LTRIM(RTRIM(s.ID)) AS PalletId,
        NULLIF(UPPER(LTRIM(RTRIM(ISNULL(si.ID_Master_Material, '')))), N'') AS OrderCode,
        NULLIF(LTRIM(RTRIM(ISNULL(si.Grade, ''))), N'') AS Grade,
        NULLIF(LTRIM(RTRIM(ISNULL(si.Color_Code, ''))), N'') AS ColorCode,
        UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(si.Grade, ''))), N' ', N''), N'-', N'')) AS NormGrade,
        CASE
            WHEN UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(si.Color_Code, ''))), N' ', N''), N'-', N'')) = N'0' THEN N''
            ELSE UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(si.Color_Code, ''))), N' ', N''), N'-', N''))
        END AS NormColor,
        CAST(ISNULL(s.Qty, 0) AS decimal(12,2)) AS StockKg,
        NULLIF(LTRIM(RTRIM(ISNULL(s.ID_Location, ''))), N'') AS Location,
        ISNULL(s.Fifo, 0) AS Fifo,
        CAST(CASE
            WHEN ISNULL(s.Qty, 0) > 0
                 AND LTRIM(RTRIM(ISNULL(s.ID_Location, ''))) <> ''
                 AND UPPER(LTRIM(RTRIM(ISNULL(s.ID_Location, '')))) <> N'OVER'
                THEN 1
            ELSE 0
        END AS bit) AS IsReadyOnRack
    FROM dbo.[Mate_Stock] s WITH (NOLOCK)
    LEFT JOIN dbo.[Mate_Store_In_New] si WITH (NOLOCK) ON si.ID = s.ID
    WHERE LTRIM(RTRIM(ISNULL(s.ID, ''))) <> '';

    -- (#PartStockSummary được chuyển xuống sau #NeedParts để chỉ tổng hợp đúng 1-2 PartNo cần thiết thay vì toàn bộ 244 Part!)

    -- Kiểm tra thông tin Tank @Tank (nếu truyền vào để tự tính khối lượng nhựa xuất từ Tank/Dryer)
    DECLARE @CleanTank            nvarchar(100) = NULLIF(LTRIM(RTRIM(ISNULL(@Tank, ''))), N'');
    DECLARE @HasTankFilter        bit           = CASE WHEN @CleanTank IS NOT NULL THEN 1 ELSE 0 END;
    DECLARE @TankExists           bit           = 0;
    DECLARE @CheckedTankId        nvarchar(100) = @CleanTank;
    DECLARE @CheckedExactTank     nvarchar(100) = N'';
    DECLARE @ResolvedExactTank    nvarchar(100) = N'';
    DECLARE @CheckedNormTank      nvarchar(100) = N'';
    DECLARE @CheckedTankPalletId  nvarchar(100) = NULL;
    DECLARE @CheckedTankDryId     nvarchar(100) = NULL;
    DECLARE @CheckedTankOnlyKg    decimal(12,2) = NULL;
    DECLARE @CheckedTankDryKg     decimal(12,2) = NULL;
    DECLARE @CheckedTankTotalKg   decimal(12,2) = NULL;
    DECLARE @IsTankPalletMismatch bit           = 0;

    IF @HasTankFilter = 1
    BEGIN
        SET @CheckedExactTank = REPLACE(UPPER(@CleanTank), N'DRYER_', N'DRIER_');
        SET @CheckedNormTank = CASE
            WHEN CHARINDEX(N'_', @CheckedExactTank) > 0 AND TRY_CAST(SUBSTRING(@CheckedExactTank, CHARINDEX(N'_', @CheckedExactTank) + 1, 50) AS int) IS NOT NULL
                THEN LEFT(@CheckedExactTank, CHARINDEX(N'_', @CheckedExactTank)) + CAST(TRY_CAST(SUBSTRING(@CheckedExactTank, CHARINDEX(N'_', @CheckedExactTank) + 1, 50) AS int) AS nvarchar(20))
            ELSE @CheckedExactTank
        END;

        SELECT TOP 1
            @TankExists          = 1,
            @CheckedTankId       = LTRIM(RTRIM(t.Tank)),
            @ResolvedExactTank   = tx.T0,
            @CheckedTankPalletId = COALESCE(NULLIF(LTRIM(RTRIM(ISNULL(t.ID, ''))), N''), NULLIF(LTRIM(RTRIM(ISNULL(dMatch.ID, ''))), N'')),
            @CheckedTankDryId    = COALESCE(NULLIF(LTRIM(RTRIM(ISNULL(dMatch.Dry, ''))), N''), pairDry.PairedDryRaw),
            @CheckedTankOnlyKg   = CAST(ROUND(ISNULL(t.Qty, 0), 2) AS decimal(12,2)),
            @CheckedTankDryKg    = CAST(ROUND(CASE
                WHEN dMatch.Dry IS NOT NULL
                     AND (
                         ISNULL(t.Qty, 0) <= 0
                         OR (
                             LTRIM(RTRIM(ISNULL(dMatch.Machinee, ''))) = ''
                             AND NOT EXISTS (
                                 SELECT 1
                                 FROM dbo.[Mate_MC_Dry_Tank] mdtD WITH (NOLOCK)
                                 CROSS APPLY (SELECT MD0 = REPLACE(UPPER(LTRIM(RTRIM(ISNULL(mdtD.ID_Dry, '')))), N'DRYER_', N'DRIER_')) mdx
                                 CROSS APPLY (
                                     SELECT MDN = CASE WHEN CHARINDEX(N'_', mdx.MD0) > 0 AND TRY_CAST(SUBSTRING(mdx.MD0, CHARINDEX(N'_', mdx.MD0) + 1, 50) AS int) IS NOT NULL
                                                       THEN LEFT(mdx.MD0, CHARINDEX(N'_', mdx.MD0)) + CAST(TRY_CAST(SUBSTRING(mdx.MD0, CHARINDEX(N'_', mdx.MD0) + 1, 50) AS int) AS nvarchar(20))
                                                       ELSE mdx.MD0 END
                                 ) mdn
                                 WHERE LTRIM(RTRIM(ISNULL(mdtD.ID_Machine, ''))) <> ''
                                   AND mdn.MDN = dMatch.NormD
                             )
                         )
                     )
                    THEN ISNULL(dMatch.Qty, 0)
                ELSE 0
            END, 2) AS decimal(12,2))
        FROM dbo.[Mate_Info_Tank] t WITH (NOLOCK)
        CROSS APPLY (
            SELECT T0 = REPLACE(UPPER(LTRIM(RTRIM(ISNULL(t.Tank, '')))), N'DRYER_', N'DRIER_')
        ) tx
        CROSS APPLY (
            SELECT TN = CASE WHEN CHARINDEX(N'_', tx.T0) > 0 AND TRY_CAST(SUBSTRING(tx.T0, CHARINDEX(N'_', tx.T0) + 1, 50) AS int) IS NOT NULL
                             THEN LEFT(tx.T0, CHARINDEX(N'_', tx.T0)) + CAST(TRY_CAST(SUBSTRING(tx.T0, CHARINDEX(N'_', tx.T0) + 1, 50) AS int) AS nvarchar(20))
                             ELSE tx.T0 END
        ) tn
        OUTER APPLY (
            SELECT TOP 1 NULLIF(LTRIM(RTRIM(ISNULL(tdp.Dry, ''))), N'') AS PairDry
            FROM dbo.[Mate_Tank_Dry_Pair] tdp WITH (NOLOCK)
            WHERE UPPER(LTRIM(RTRIM(ISNULL(tdp.Tank, '')))) = tx.T0
        ) tp
        CROSS APPLY (
            SELECT PairedDryRaw = COALESCE(NULLIF(LTRIM(RTRIM(ISNULL(t.Dry, ''))), N''), tp.PairDry)
        ) pairDry
        OUTER APPLY (
            SELECT TOP 1
                d.Dry,
                d.ID,
                d.Qty,
                d.Machinee,
                dn.NormD
            FROM dbo.[Mate_Info_Dry] d WITH (NOLOCK)
            CROSS APPLY (
                SELECT
                    D0 = REPLACE(UPPER(LTRIM(RTRIM(ISNULL(d.Dry, '')))), N'DRYER_', N'DRIER_'),
                    PD0 = REPLACE(UPPER(LTRIM(RTRIM(ISNULL(pairDry.PairedDryRaw, '')))), N'DRYER_', N'DRIER_')
            ) dx
            CROSS APPLY (
                SELECT
                    NormD = CASE WHEN CHARINDEX(N'_', dx.D0) > 0 AND TRY_CAST(SUBSTRING(dx.D0, CHARINDEX(N'_', dx.D0) + 1, 50) AS int) IS NOT NULL
                                 THEN LEFT(dx.D0, CHARINDEX(N'_', dx.D0)) + CAST(TRY_CAST(SUBSTRING(dx.D0, CHARINDEX(N'_', dx.D0) + 1, 50) AS int) AS nvarchar(20)) ELSE dx.D0 END,
                    NormPD = CASE WHEN CHARINDEX(N'_', dx.PD0) > 0 AND TRY_CAST(SUBSTRING(dx.PD0, CHARINDEX(N'_', dx.PD0) + 1, 50) AS int) IS NOT NULL
                                  THEN LEFT(dx.PD0, CHARINDEX(N'_', dx.PD0)) + CAST(TRY_CAST(SUBSTRING(dx.PD0, CHARINDEX(N'_', dx.PD0) + 1, 50) AS int) AS nvarchar(20)) ELSE dx.PD0 END
            ) dn
            WHERE pairDry.PairedDryRaw IS NOT NULL
              AND (dx.D0 = dx.PD0 OR dn.NormD = dn.NormPD)
            ORDER BY CASE WHEN dx.D0 = dx.PD0 THEN 0 ELSE 1 END, d.Dry ASC
        ) dMatch
        WHERE tx.T0 = @CheckedExactTank OR tn.TN = @CheckedNormTank
        ORDER BY CASE WHEN tx.T0 = @CheckedExactTank THEN 0 ELSE 1 END, t.Tank ASC;

        IF @TankExists = 1
            SET @CheckedTankTotalKg = ISNULL(@CheckedTankOnlyKg, 0.00) + ISNULL(@CheckedTankDryKg, 0.00);
    END;

    -- Kiểm tra thông tin Pallet @ID_In (nếu người dùng / súng barcode truyền vào)
    DECLARE @CleanPalletId          nvarchar(100) = NULLIF(LTRIM(RTRIM(ISNULL(@ID_In, ''))), N'');
    DECLARE @HasPalletFilter        bit           = CASE WHEN @CleanPalletId IS NOT NULL THEN 1 ELSE 0 END;
    DECLARE @PalletExists           bit           = 0;
    DECLARE @CheckedPalletId        nvarchar(100) = @CleanPalletId;
    DECLARE @CheckedPalletOrderCode nvarchar(50)  = NULL;
    DECLARE @CheckedPalletNormGrade nvarchar(100) = N'';
    DECLARE @CheckedPalletNormColor nvarchar(100) = N'';
    DECLARE @CheckedPalletStockKg   decimal(12,2) = NULL;
    DECLARE @CheckedPalletLocation  nvarchar(50)  = NULL;
    DECLARE @CheckedPalletFifo      int           = NULL;
    DECLARE @PalletFifoCheck        nvarchar(200) = NULL;
    DECLARE @HasMaterialIdentity    bit           = 0;

    IF @HasPalletFilter = 1
    BEGIN
        SELECT TOP 1
            @PalletExists           = 1,
            @CheckedPalletId        = sp.PalletId,
            @CheckedPalletOrderCode = sp.OrderCode,
            @CheckedPalletNormGrade = sp.NormGrade,
            @CheckedPalletNormColor = sp.NormColor,
            @CheckedPalletStockKg   = sp.StockKg,
            @CheckedPalletLocation  = sp.Location,
            @CheckedPalletFifo      = sp.Fifo
        FROM #StockPallets sp
        WHERE UPPER(sp.PalletId) = UPPER(@CleanPalletId);

        -- Nếu Pallet đã xuất hết khỏi Mate_Stock vào Tank, tra tiếp lịch sử nhập Mate_Store_In_New / Mate_Stock_Again khi có truyền @Tank
        IF @PalletExists = 0 AND @HasTankFilter = 1
        BEGIN
            SELECT TOP 1
                @PalletExists           = 1,
                @CheckedPalletId        = LTRIM(RTRIM(si.ID)),
                @CheckedPalletOrderCode = NULLIF(UPPER(LTRIM(RTRIM(ISNULL(si.ID_Master_Material, '')))), N''),
                @CheckedPalletNormGrade = UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(si.Grade, ''))), N' ', N''), N'-', N'')),
                @CheckedPalletNormColor = CASE
                    WHEN UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(si.Color_Code, ''))), N' ', N''), N'-', N'')) = N'0' THEN N''
                    ELSE UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(si.Color_Code, ''))), N' ', N''), N'-', N''))
                END,
                @CheckedPalletStockKg   = CAST(0.00 AS decimal(12,2))
            FROM dbo.[Mate_Store_In_New] si WITH (NOLOCK)
            WHERE UPPER(LTRIM(RTRIM(ISNULL(si.ID, '')))) = UPPER(@CleanPalletId);

            IF @PalletExists = 0
            BEGIN
                SELECT TOP 1
                    @PalletExists           = 1,
                    @CheckedPalletId        = COALESCE(NULLIF(LTRIM(RTRIM(ISNULL(sa.ID_Old, ''))), N''), @CleanPalletId),
                    @CheckedPalletNormGrade = UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(sa.Grade, ''))), N' ', N''), N'-', N'')),
                    @CheckedPalletNormColor = CASE
                        WHEN UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(sa.Color, ''))), N' ', N''), N'-', N'')) = N'0' THEN N''
                        ELSE UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(sa.Color, ''))), N' ', N''), N'-', N''))
                    END,
                    @CheckedPalletStockKg   = CAST(0.00 AS decimal(12,2))
                FROM dbo.[Mate_Stock_Again] sa WITH (NOLOCK)
                WHERE UPPER(LTRIM(RTRIM(ISNULL(sa.ID_Old, '')))) = UPPER(@CleanPalletId)
                   OR (UPPER(@CleanPalletId) LIKE N'AGAIN:%' AND sa.ID = TRY_CAST(LTRIM(RTRIM(SUBSTRING(@CleanPalletId, 7, 30))) AS int))
                   OR CAST(sa.ID AS nvarchar(50)) = UPPER(@CleanPalletId)
                ORDER BY
                    CASE
                        WHEN UPPER(@CleanPalletId) LIKE N'AGAIN:%' AND sa.ID = TRY_CAST(LTRIM(RTRIM(SUBSTRING(@CleanPalletId, 7, 30))) AS int) THEN 0
                        WHEN UPPER(LTRIM(RTRIM(ISNULL(sa.ID_Old, '')))) = UPPER(@CleanPalletId) THEN 1
                        ELSE 2
                    END,
                    sa.ID DESC;
            END;
        END;

        IF @PalletExists = 0
        BEGIN
            SET @PalletFifoCheck = N'PALLET_NOT_FOUND';
        END
        ELSE
        BEGIN
            SET @HasMaterialIdentity = 1;
            DECLARE @FirstFifoVal int           = NULL;
            DECLARE @FirstFifoId  nvarchar(100) = NULL;
            DECLARE @FirstFifoLoc nvarchar(50)  = NULL;

            SELECT TOP 1
                @FirstFifoVal = spf.Fifo,
                @FirstFifoId  = spf.PalletId,
                @FirstFifoLoc = spf.Location
            FROM #StockPallets spf
            WHERE spf.IsReadyOnRack = 1
              AND (
                  (@CheckedPalletOrderCode IS NOT NULL AND spf.OrderCode = @CheckedPalletOrderCode)
                  OR (@CheckedPalletOrderCode IS NULL AND @CheckedPalletNormGrade <> N'' AND spf.NormGrade = @CheckedPalletNormGrade AND spf.NormColor = @CheckedPalletNormColor)
              )
            ORDER BY spf.Fifo ASC, spf.PalletId ASC;

            IF ISNULL(@CheckedPalletStockKg, 0) <= 0 AND @HasTankFilter = 1 AND ISNULL(@CheckedTankTotalKg, 0) > 0
                SET @PalletFifoCheck = N'LOADED_IN_TANK';
            ELSE IF ISNULL(@CheckedPalletStockKg, 0) <= 0
                SET @PalletFifoCheck = N'WARN_EMPTY_PALLET';
            ELSE IF @CheckedPalletLocation IS NULL
                SET @PalletFifoCheck = N'WARN_NO_LOCATION';
            ELSE IF UPPER(@CheckedPalletLocation) = N'OVER'
                SET @PalletFifoCheck = N'WARN_IN_OVER_AREA';
            ELSE IF @FirstFifoVal IS NOT NULL AND @CheckedPalletFifo IS NOT NULL AND @CheckedPalletFifo > @FirstFifoVal
                SET @PalletFifoCheck = N'WARN_NOT_FIRST_FIFO (First: ' + @FirstFifoId + N'@' + ISNULL(@FirstFifoLoc, N'NO_LOC') + N', FIFO#' + CAST(@FirstFifoVal AS nvarchar(20)) + N')';
            ELSE
                SET @PalletFifoCheck = N'FIFO_OK';
        END;

        -- Đối chiếu Pallet truyền vào với Pallet đang nằm sẵn trong Tank (nếu Tank đang có nhựa > 0)
        IF @HasTankFilter = 1 AND @TankExists = 1 AND ISNULL(@CheckedTankTotalKg, 0) > 0
           AND @CheckedTankPalletId IS NOT NULL AND UPPER(@CheckedTankPalletId) <> UPPER(@CleanPalletId)
        BEGIN
            SET @IsTankPalletMismatch = 1;
        END;
    END
    ELSE IF @HasTankFilter = 1 AND @TankExists = 1 AND @CheckedTankPalletId IS NOT NULL
    BEGIN
        -- Khi chỉ truyền @Tank (không truyền @ID_In), tự nhận diện loại nhựa từ Pallet đang chứa trong Tank!
        SELECT TOP 1
            @HasMaterialIdentity    = 1,
            @CheckedPalletOrderCode = NULLIF(UPPER(LTRIM(RTRIM(ISNULL(si.ID_Master_Material, '')))), N''),
            @CheckedPalletNormGrade = UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(si.Grade, ''))), N' ', N''), N'-', N'')),
            @CheckedPalletNormColor = CASE
                WHEN UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(si.Color_Code, ''))), N' ', N''), N'-', N'')) = N'0' THEN N''
                ELSE UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(si.Color_Code, ''))), N' ', N''), N'-', N''))
            END
        FROM dbo.[Mate_Store_In_New] si WITH (NOLOCK)
        WHERE UPPER(LTRIM(RTRIM(ISNULL(si.ID, '')))) = UPPER(@CheckedTankPalletId);

        IF @HasMaterialIdentity = 0
        BEGIN
            SELECT TOP 1
                @HasMaterialIdentity    = 1,
                @CheckedPalletNormGrade = UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(sa.Grade, ''))), N' ', N''), N'-', N'')),
                @CheckedPalletNormColor = CASE
                    WHEN UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(sa.Color, ''))), N' ', N''), N'-', N'')) = N'0' THEN N''
                    ELSE UPPER(REPLACE(REPLACE(LTRIM(RTRIM(ISNULL(sa.Color, ''))), N' ', N''), N'-', N''))
                END
            FROM dbo.[Mate_Stock_Again] sa WITH (NOLOCK)
            WHERE UPPER(LTRIM(RTRIM(ISNULL(sa.ID_Old, '')))) = UPPER(@CheckedTankPalletId)
               OR (UPPER(@CheckedTankPalletId) LIKE N'AGAIN:%' AND sa.ID = TRY_CAST(LTRIM(RTRIM(SUBSTRING(@CheckedTankPalletId, 7, 30))) AS int))
               OR CAST(sa.ID AS nvarchar(50)) = UPPER(@CheckedTankPalletId)
            ORDER BY
                CASE
                    WHEN UPPER(@CheckedTankPalletId) LIKE N'AGAIN:%' AND sa.ID = TRY_CAST(LTRIM(RTRIM(SUBSTRING(@CheckedTankPalletId, 7, 30))) AS int) THEN 0
                    WHEN UPPER(LTRIM(RTRIM(ISNULL(sa.ID_Old, '')))) = UPPER(@CheckedTankPalletId) THEN 1
                    ELSE 2
                END,
                sa.ID DESC;
        END;
    END;

    DECLARE @IsWeightFromTank   bit           = CASE WHEN @RequestKg IS NULL AND @HasTankFilter = 1 THEN 1 ELSE 0 END;
    DECLARE @EffectiveRequestKg decimal(12,2) = CASE
        WHEN @RequestKg IS NOT NULL THEN @RequestKg
        WHEN @HasTankFilter = 1 AND @TankExists = 1 THEN @CheckedTankTotalKg
        ELSE NULL
    END;

    -- Đọc lịch sử xuất nhựa vào Tank trong cửa sổ ngày sản xuất [@DayStart, @DayEnd) từ Mate_His_Input_Tank
    IF OBJECT_ID('tempdb..#TankHistoryToday') IS NOT NULL DROP TABLE #TankHistoryToday;

    CREATE TABLE #TankHistoryToday (
        HisId       int           NOT NULL PRIMARY KEY,
        MachineCode nvarchar(20)  NOT NULL,
        QtyKg       decimal(12,2) NOT NULL,
        OrderCode   nvarchar(50)  NULL,
        NormGrade   nvarchar(100) NOT NULL,
        NormColor   nvarchar(100) NOT NULL
    );

    ;WITH RawTankHis AS (
        SELECT
            h.ID AS HisId,
            CAST(ROUND(ISNULL(h.Qty, 0), 2) AS decimal(12,2)) AS QtyKg,
            h.sDate,
            cid.CleanIdIn,
            UPPER(LTRIM(RTRIM(ISNULL(h.MC, '')))) AS RawMc,
            rt.RawT AS ExactTank,
            rt.RawD AS ExactDry,
            eq.NormTank,
            eq.NormDry,
            NULLIF(UPPER(LTRIM(RTRIM(ISNULL(si.ID_Master_Material, '')))), N'') AS OrderCode,
            UPPER(REPLACE(REPLACE(LTRIM(RTRIM(COALESCE(NULLIF(LTRIM(RTRIM(si.Grade)), ''), sa.Grade, ''))), N' ', N''), N'-', N'')) AS NormGrade,
            CASE
                WHEN UPPER(REPLACE(REPLACE(LTRIM(RTRIM(COALESCE(NULLIF(LTRIM(RTRIM(si.Color_Code)), ''), sa.Color, ''))), N' ', N''), N'-', N'')) = N'0' THEN N''
                ELSE UPPER(REPLACE(REPLACE(LTRIM(RTRIM(COALESCE(NULLIF(LTRIM(RTRIM(si.Color_Code)), ''), sa.Color, ''))), N' ', N''), N'-', N''))
            END AS NormColor
        FROM dbo.[Mate_His_Input_Tank] h WITH (NOLOCK)
        CROSS APPLY (
            SELECT CleanIdIn = LTRIM(RTRIM(ISNULL(h.ID_In, '')))
        ) cid
        LEFT JOIN dbo.[Mate_Store_In_New] si WITH (NOLOCK)
            ON si.ID = cid.CleanIdIn
        OUTER APPLY (
            SELECT TOP 1 s2.Grade, s2.Color
            FROM dbo.[Mate_Stock_Again] s2 WITH (NOLOCK)
            WHERE cid.CleanIdIn <> ''
              AND (
                  UPPER(LTRIM(RTRIM(ISNULL(s2.ID_Old, '')))) = UPPER(cid.CleanIdIn)
                  OR (UPPER(cid.CleanIdIn) LIKE 'AGAIN:%' AND s2.ID = TRY_CAST(LTRIM(RTRIM(SUBSTRING(cid.CleanIdIn, 7, 30))) AS int))
                  OR CAST(s2.ID AS varchar(50)) = cid.CleanIdIn
              )
            ORDER BY
                CASE
                    WHEN UPPER(cid.CleanIdIn) LIKE 'AGAIN:%' AND s2.ID = TRY_CAST(LTRIM(RTRIM(SUBSTRING(cid.CleanIdIn, 7, 30))) AS int) THEN 0
                    WHEN UPPER(LTRIM(RTRIM(ISNULL(s2.ID_Old, '')))) = UPPER(cid.CleanIdIn) THEN 1
                    ELSE 2
                END,
                s2.ID DESC
        ) sa
        CROSS APPLY (
            SELECT
                RawT = REPLACE(UPPER(LTRIM(RTRIM(ISNULL(h.ID_Tank, '')))), N'DRYER_', N'DRIER_'),
                RawD = REPLACE(UPPER(LTRIM(RTRIM(ISNULL(h.ID_Dry, '')))), N'DRYER_', N'DRIER_')
        ) rt
        CROSS APPLY (
            SELECT
                NormTank = CASE
                    WHEN CHARINDEX(N'_', rt.RawT) > 0 AND TRY_CAST(SUBSTRING(rt.RawT, CHARINDEX(N'_', rt.RawT) + 1, 50) AS int) IS NOT NULL
                        THEN LEFT(rt.RawT, CHARINDEX(N'_', rt.RawT)) + CAST(TRY_CAST(SUBSTRING(rt.RawT, CHARINDEX(N'_', rt.RawT) + 1, 50) AS int) AS nvarchar(20))
                    ELSE rt.RawT
                END,
                NormDry = CASE
                    WHEN CHARINDEX(N'_', rt.RawD) > 0 AND TRY_CAST(SUBSTRING(rt.RawD, CHARINDEX(N'_', rt.RawD) + 1, 50) AS int) IS NOT NULL
                        THEN LEFT(rt.RawD, CHARINDEX(N'_', rt.RawD)) + CAST(TRY_CAST(SUBSTRING(rt.RawD, CHARINDEX(N'_', rt.RawD) + 1, 50) AS int) AS nvarchar(20))
                    ELSE rt.RawD
                END
        ) eq
        WHERE h.sDate >= @DayStart
          AND h.sDate < @DayEnd
          AND ISNULL(h.Qty, 0) > 0
    )
    INSERT INTO #TankHistoryToday (HisId, MachineCode, QtyKg, OrderCode, NormGrade, NormColor)
    SELECT
        r.HisId,
        normMc.MachineCode,
        r.QtyKg,
        r.OrderCode,
        r.NormGrade,
        r.NormColor
    FROM RawTankHis r
    OUTER APPLY (
        -- Kiểm tra xem Tank này hiện có đang ở trạng thái chờ Prepare (chưa gắn ra máy) hay chính là @Tank đang check Out
        SELECT IsPendingUnattachedTank = CASE
            WHEN r.RawMc <> N'' THEN 0
            WHEN @HasTankFilter = 1 AND (
                (@TankExists = 1 AND r.ExactTank = @ResolvedExactTank)
                OR (@TankExists = 0 AND (r.ExactTank = @CheckedExactTank OR (r.NormTank <> N'' AND r.NormTank = @CheckedNormTank)))
            ) THEN 1
            WHEN r.ExactTank <> N'' AND EXISTS (
                SELECT 1
                FROM dbo.[Mate_Info_Tank] itP WITH (NOLOCK)
                WHERE UPPER(LTRIM(RTRIM(ISNULL(itP.Stat, '')))) = N'PREPARE'
                  AND REPLACE(UPPER(LTRIM(RTRIM(ISNULL(itP.Tank, '')))), N'DRYER_', N'DRIER_') = r.ExactTank
                  AND UPPER(LTRIM(RTRIM(ISNULL(itP.ID, '')))) = UPPER(LTRIM(RTRIM(ISNULL(r.CleanIdIn, ''))))
                  AND (itP.TimePrepare IS NULL OR ABS(DATEDIFF(MINUTE, r.sDate, itP.TimePrepare)) <= 15)
            ) THEN 1
            ELSE 0
        END
    ) pend
    OUTER APPLY (
        SELECT TOP 1 UPPER(LTRIM(RTRIM(htm.Mch))) AS MchRaw
        FROM dbo.[Mate_His_Tank_Dry_Mch] htm WITH (NOLOCK)
        CROSS APPLY (
            SELECT
                T = REPLACE(UPPER(LTRIM(RTRIM(ISNULL(htm.Tank, '')))), N'DRYER_', N'DRIER_'),
                D = REPLACE(UPPER(LTRIM(RTRIM(ISNULL(htm.Dry, '')))), N'DRYER_', N'DRIER_')
        ) ht0
        CROSS APPLY (
            SELECT
                NT = CASE WHEN CHARINDEX(N'_', ht0.T) > 0 AND TRY_CAST(SUBSTRING(ht0.T, CHARINDEX(N'_', ht0.T) + 1, 50) AS int) IS NOT NULL
                          THEN LEFT(ht0.T, CHARINDEX(N'_', ht0.T)) + CAST(TRY_CAST(SUBSTRING(ht0.T, CHARINDEX(N'_', ht0.T) + 1, 50) AS int) AS nvarchar(20)) ELSE ht0.T END,
                ND = CASE WHEN CHARINDEX(N'_', ht0.D) > 0 AND TRY_CAST(SUBSTRING(ht0.D, CHARINDEX(N'_', ht0.D) + 1, 50) AS int) IS NOT NULL
                          THEN LEFT(ht0.D, CHARINDEX(N'_', ht0.D)) + CAST(TRY_CAST(SUBSTRING(ht0.D, CHARINDEX(N'_', ht0.D) + 1, 50) AS int) AS nvarchar(20)) ELSE ht0.D END
        ) ht
        WHERE r.RawMc = N''
          AND LTRIM(RTRIM(ISNULL(htm.Mch, ''))) <> ''
          AND htm.sTime >= CASE WHEN pend.IsPendingUnattachedTank = 1 THEN r.sDate ELSE DATEADD(HOUR, -12, @DayStart) END
          AND htm.sTime <= @DayEnd
          AND ((r.NormTank <> N'' AND ht.NT = r.NormTank) OR (r.NormDry <> N'' AND ht.ND = r.NormDry))
        ORDER BY
            CASE WHEN (r.NormTank <> N'' AND ht.NT = r.NormTank) AND (r.NormDry <> N'' AND ht.ND = r.NormDry) THEN 0 ELSE 1 END,
            CASE WHEN r.ExactTank <> N'' AND ht0.T = r.ExactTank THEN 0 ELSE 1 END,
            CASE WHEN r.NormTank <> N'' AND ht.NT = r.NormTank THEN 0 ELSE 1 END,
            CASE WHEN htm.sTime >= r.sDate THEN 0 ELSE 1 END,
            ABS(DATEDIFF(SECOND, r.sDate, htm.sTime)) ASC,
            htm.ID DESC
    ) fbHis
    OUTER APPLY (
        SELECT TOP 1 UPPER(LTRIM(RTRIM(mdt.ID_Machine))) AS MchRaw
        FROM dbo.[Mate_MC_Dry_Tank] mdt WITH (NOLOCK)
        CROSS APPLY (
            SELECT
                T1 = REPLACE(UPPER(LTRIM(RTRIM(ISNULL(mdt.ID_Tank, '')))), N'DRYER_', N'DRIER_'),
                T2 = REPLACE(UPPER(LTRIM(RTRIM(ISNULL(mdt.ID_Tank_2, '')))), N'DRYER_', N'DRIER_'),
                T3 = REPLACE(UPPER(LTRIM(RTRIM(ISNULL(mdt.ID_Tank_3, '')))), N'DRYER_', N'DRIER_'),
                D1 = REPLACE(UPPER(LTRIM(RTRIM(ISNULL(mdt.ID_Dry, '')))), N'DRYER_', N'DRIER_')
        ) md0
        CROSS APPLY (
            SELECT
                NT1 = CASE WHEN CHARINDEX(N'_', md0.T1) > 0 AND TRY_CAST(SUBSTRING(md0.T1, CHARINDEX(N'_', md0.T1) + 1, 50) AS int) IS NOT NULL
                           THEN LEFT(md0.T1, CHARINDEX(N'_', md0.T1)) + CAST(TRY_CAST(SUBSTRING(md0.T1, CHARINDEX(N'_', md0.T1) + 1, 50) AS int) AS nvarchar(20)) ELSE md0.T1 END,
                NT2 = CASE WHEN CHARINDEX(N'_', md0.T2) > 0 AND TRY_CAST(SUBSTRING(md0.T2, CHARINDEX(N'_', md0.T2) + 1, 50) AS int) IS NOT NULL
                           THEN LEFT(md0.T2, CHARINDEX(N'_', md0.T2)) + CAST(TRY_CAST(SUBSTRING(md0.T2, CHARINDEX(N'_', md0.T2) + 1, 50) AS int) AS nvarchar(20)) ELSE md0.T2 END,
                NT3 = CASE WHEN CHARINDEX(N'_', md0.T3) > 0 AND TRY_CAST(SUBSTRING(md0.T3, CHARINDEX(N'_', md0.T3) + 1, 50) AS int) IS NOT NULL
                           THEN LEFT(md0.T3, CHARINDEX(N'_', md0.T3)) + CAST(TRY_CAST(SUBSTRING(md0.T3, CHARINDEX(N'_', md0.T3) + 1, 50) AS int) AS nvarchar(20)) ELSE md0.T3 END,
                ND1 = CASE WHEN CHARINDEX(N'_', md0.D1) > 0 AND TRY_CAST(SUBSTRING(md0.D1, CHARINDEX(N'_', md0.D1) + 1, 50) AS int) IS NOT NULL
                           THEN LEFT(md0.D1, CHARINDEX(N'_', md0.D1)) + CAST(TRY_CAST(SUBSTRING(md0.D1, CHARINDEX(N'_', md0.D1) + 1, 50) AS int) AS nvarchar(20)) ELSE md0.D1 END
        ) md
        WHERE r.RawMc = N''
          AND pend.IsPendingUnattachedTank = 0
          AND fbHis.MchRaw IS NULL
          AND LTRIM(RTRIM(ISNULL(mdt.ID_Machine, ''))) <> ''
          AND (
              (r.NormTank <> N'' AND r.NormTank IN (md.NT1, md.NT2, md.NT3))
              OR (r.NormDry <> N'' AND md.ND1 = r.NormDry)
          )
        ORDER BY
            CASE WHEN (r.NormTank <> N'' AND r.NormTank IN (md.NT1, md.NT2, md.NT3)) AND (r.NormDry <> N'' AND md.ND1 = r.NormDry) THEN 0 ELSE 1 END,
            CASE WHEN r.ExactTank <> N'' AND r.ExactTank IN (md0.T1, md0.T2, md0.T3) THEN 0 ELSE 1 END,
            CASE WHEN r.NormTank <> N'' AND r.NormTank IN (md.NT1, md.NT2, md.NT3) THEN 0 ELSE 1 END,
            mdt.ID_Machine ASC
    ) fbCur
    OUTER APPLY (
        SELECT TOP 1 UPPER(LTRIM(RTRIM(idr.Machinee))) AS MchRaw
        FROM dbo.[Mate_Info_Dry] idr WITH (NOLOCK)
        CROSS APPLY (SELECT D = REPLACE(UPPER(LTRIM(RTRIM(ISNULL(idr.Dry, '')))), N'DRYER_', N'DRIER_')) id0
        CROSS APPLY (
            SELECT ND = CASE WHEN CHARINDEX(N'_', id0.D) > 0 AND TRY_CAST(SUBSTRING(id0.D, CHARINDEX(N'_', id0.D) + 1, 50) AS int) IS NOT NULL
                             THEN LEFT(id0.D, CHARINDEX(N'_', id0.D)) + CAST(TRY_CAST(SUBSTRING(id0.D, CHARINDEX(N'_', id0.D) + 1, 50) AS int) AS nvarchar(20)) ELSE id0.D END
        ) idn
        WHERE r.RawMc = N''
          AND pend.IsPendingUnattachedTank = 0
          AND fbHis.MchRaw IS NULL
          AND fbCur.MchRaw IS NULL
          AND LTRIM(RTRIM(ISNULL(idr.Machinee, ''))) <> ''
          AND r.NormDry <> N''
          AND idn.ND = r.NormDry
        ORDER BY idr.Dry ASC
    ) fbDry
    CROSS APPLY (
        SELECT PickedRaw = COALESCE(NULLIF(r.RawMc, N''), fbHis.MchRaw, fbCur.MchRaw, fbDry.MchRaw, N'')
    ) pk
    CROSS APPLY (
        SELECT CleanTok = LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(pk.PickedRaw, N'-', N' '), N'_', N' '), N'(', N' ')))
    ) ct
    CROSS APPLY (
        SELECT FirstTok = CASE WHEN CHARINDEX(N' ', ct.CleanTok) > 1 THEN LEFT(ct.CleanTok, CHARINDEX(N' ', ct.CleanTok) - 1) ELSE ct.CleanTok END
    ) ft
    CROSS APPLY (
        SELECT MachineCode = CASE
            WHEN LEN(ft.FirstTok) = 2 AND SUBSTRING(ft.FirstTok, 1, 1) LIKE N'[A-Z]' AND SUBSTRING(ft.FirstTok, 2, 1) LIKE N'[0-9]'
                THEN LEFT(ft.FirstTok, 1) + N'0' + RIGHT(ft.FirstTok, 1)
            ELSE ft.FirstTok
        END
    ) normMc
    WHERE normMc.MachineCode <> N'';

    -- =====================================================================================
    -- 2. Đọc trạng thái khuôn & Cycle Time thực tế từ máy đúc qua OPENQUERY([10.16.2.9], ...):
    --    - Khi có truyền @May hợp lệ, chỉ kiểm tra & đọc ĐÚNG máy đó (~1-5ms qua LAN!)
    --    - Dùng OPENQUERY đẩy TOP 1 xuống [10.16.2.9] nên KHÔNG kéo cả bảng lớn qua mạng
    --      và KHÔNG BAO GIỜ gây lỗi MSDTC (Msg 7391).
    -- =====================================================================================
    IF OBJECT_ID('tempdb..#LiveMachine') IS NOT NULL DROP TABLE #LiveMachine;

    CREATE TABLE #LiveMachine (
        MachineCode    nvarchar(20)  NOT NULL PRIMARY KEY,
        MachineName    nvarchar(100) NOT NULL,
        Vendor         nvarchar(20)  NOT NULL,
        LiveStatusCode int           NULL,
        LiveStatusTime datetime      NULL,
        LiveMoldRaw    nvarchar(100) NULL,
        LiveMoldTime   datetime      NULL,
        LiveShotCT     decimal(10,2) NULL,
        LiveShotTime   datetime      NULL,
        LivePartNo     nvarchar(50)  NULL,
        LiveDieNo      nvarchar(50)  NULL
    );

    -- Chỉ truy vấn danh sách bảng cho đúng Vendor cần đọc (tránh tải thừa sys.tables của cả 2 DB)
    IF OBJECT_ID('tempdb..#RemoteDbMachineTables') IS NOT NULL DROP TABLE #RemoteDbMachineTables;
    CREATE TABLE #RemoteDbMachineTables (TblName sysname NOT NULL PRIMARY KEY);

    IF EXISTS (
        SELECT 1 FROM #MachineCatalog c
        WHERE c.Vendor = N'JSW' AND c.CleanIP IS NOT NULL
          AND (@HasMachineFilter = 0 OR EXISTS (SELECT 1 FROM #RequestedMachines rm WHERE rm.IsValid = 1 AND rm.MachineCode = c.MachineCode))
    )
    BEGIN
        BEGIN TRY
            DECLARE @JswTblFilter nvarchar(MAX) = N'';
            IF @HasMachineFilter = 1
            BEGIN
                SELECT @JswTblFilter = STUFF((
                    SELECT N',' + QUOTENAME(c.CleanIP + N'_MCHSTS', '''') + N',' + QUOTENAME(c.CleanIP + N'_SHOT', '''')
                    FROM #MachineCatalog c
                    WHERE c.Vendor = N'JSW' AND c.CleanIP IS NOT NULL
                      AND EXISTS (SELECT 1 FROM #RequestedMachines rm WHERE rm.IsValid = 1 AND rm.MachineCode = c.MachineCode)
                    FOR XML PATH(''), TYPE
                ).value('.', 'nvarchar(max)'), 1, 1, N'');
            END;
            DECLARE @JswSysInner nvarchar(MAX) =
                N'SELECT name AS TblName FROM [DB_MACHINE].[sys].[tables]' +
                CASE WHEN ISNULL(@JswTblFilter, N'') <> N'' THEN N' WHERE name IN (' + @JswTblFilter + N')' ELSE N'' END;
            DECLARE @JswSysRun nvarchar(MAX) = CASE
                WHEN @SrvPrefix = N'' THEN N'INSERT INTO #RemoteDbMachineTables (TblName) ' + @JswSysInner + N';'
                ELSE N'INSERT INTO #RemoteDbMachineTables (TblName) SELECT TblName FROM OPENQUERY([10.16.2.9], ''' + REPLACE(@JswSysInner, N'''', N'''''') + N''');'
            END;
            EXEC (@JswSysRun);
        END TRY
        BEGIN CATCH END CATCH;
    END;

    IF OBJECT_ID('tempdb..#RemoteDb01MchlogTables') IS NOT NULL DROP TABLE #RemoteDb01MchlogTables;
    CREATE TABLE #RemoteDb01MchlogTables (TblName sysname NOT NULL PRIMARY KEY);

    IF EXISTS (
        SELECT 1 FROM #MachineCatalog c
        WHERE c.Vendor = N'Sumitomo' AND c.SumiPadId IS NOT NULL
          AND (@HasMachineFilter = 0 OR EXISTS (SELECT 1 FROM #RequestedMachines rm WHERE rm.IsValid = 1 AND rm.MachineCode = c.MachineCode))
    )
    BEGIN
        BEGIN TRY
            DECLARE @SumiTblFilter nvarchar(MAX) = N'';
            IF @HasMachineFilter = 1
            BEGIN
                SELECT @SumiTblFilter = STUFF((
                    SELECT N',' + QUOTENAME(N'LG11_' + c.SumiPadId + N'MCHSTS', '''')
                         + N',' + QUOTENAME(N'SM07_' + c.SumiPadId + N'ICND', '''')
                         + N',' + QUOTENAME(N'LG09_' + c.SumiPadId + N'SHOT', '''')
                    FROM #MachineCatalog c
                    WHERE c.Vendor = N'Sumitomo' AND c.SumiPadId IS NOT NULL
                      AND EXISTS (SELECT 1 FROM #RequestedMachines rm WHERE rm.IsValid = 1 AND rm.MachineCode = c.MachineCode)
                    FOR XML PATH(''), TYPE
                ).value('.', 'nvarchar(max)'), 1, 1, N'');
            END;
            DECLARE @SumiSysInner nvarchar(MAX) =
                N'SELECT name AS TblName FROM [DB01_MCHLOG].[sys].[tables]' +
                CASE WHEN ISNULL(@SumiTblFilter, N'') <> N'' THEN N' WHERE name IN (' + @SumiTblFilter + N')' ELSE N'' END;
            DECLARE @SumiSysRun nvarchar(MAX) = CASE
                WHEN @SrvPrefix = N'' THEN N'INSERT INTO #RemoteDb01MchlogTables (TblName) ' + @SumiSysInner + N';'
                ELSE N'INSERT INTO #RemoteDb01MchlogTables (TblName) SELECT TblName FROM OPENQUERY([10.16.2.9], ''' + REPLACE(@SumiSysInner, N'''', N'''''') + N''');'
            END;
            EXEC (@SumiSysRun);
        END TRY
        BEGIN CATCH END CATCH;
    END;

    DECLARE @CutoffExpr nvarchar(60) = N'CONVERT(datetime, ''' + CONVERT(nvarchar(23), @CutoffTime, 126) + N''', 126)';

    IF OBJECT_ID('tempdb..#LiveQueries') IS NOT NULL DROP TABLE #LiveQueries;
    CREATE TABLE #LiveQueries (
        Seq int IDENTITY(1,1) PRIMARY KEY,
        SqlFrag nvarchar(max) NOT NULL
    );

    -- 2A. Máy JSW
    INSERT INTO #LiveQueries (SqlFrag)
    SELECT
        N'SELECT N' + QUOTENAME(c.MachineCode, '''') + N' AS MachineCode, N' + QUOTENAME(c.MachineName, '''') + N' AS MachineName, N''JSW'' AS Vendor, ' +
        N'st.STATUS_CODE AS LiveStatusCode, st.STATUS_TIMESTAMP AS LiveStatusTime, md.MoldNote AS LiveMoldRaw, md.MoldTime AS LiveMoldTime, ' +
        CASE WHEN EXISTS (SELECT 1 FROM #RemoteDbMachineTables rt WHERE rt.TblName = c.CleanIP + N'_SHOT')
             THEN N'sh.LiveCT AS LiveShotCT, sh.SHOT_DATETIME AS LiveShotTime '
             ELSE N'CAST(NULL AS decimal(10,2)) AS LiveShotCT, CAST(NULL AS datetime) AS LiveShotTime '
        END +
        N'FROM (SELECT 1 AS dummy) d ' +
        N'OUTER APPLY (' +
            N'SELECT TOP 1 s.STATUS_CODE, s.STATUS_TIMESTAMP ' +
            N'FROM [DB_MACHINE].[dbo].' + QUOTENAME(c.CleanIP + N'_MCHSTS') + N' s WITH (NOLOCK) ' +
            N'WHERE s.STATUS_CODE NOT IN (6, 7, 8) AND s.STATUS_TIMESTAMP <= ' + @CutoffExpr + N' ' +
            N'ORDER BY s.STATUS_TIMESTAMP DESC, s.STATUS_LOG_INFO_ID DESC' +
        N') st ' +
        N'OUTER APPLY (' +
            N'SELECT TOP 1 LTRIM(RTRIM(n.NOTE)) AS MoldNote, n.STATUS_TIMESTAMP AS MoldTime ' +
            N'FROM [DB_MACHINE].[dbo].' + QUOTENAME(c.CleanIP + N'_MCHSTS') + N' n WITH (NOLOCK) ' +
            N'WHERE n.STATUS_CODE = 1 AND n.NOTE IS NOT NULL AND LTRIM(RTRIM(n.NOTE)) <> N'''' AND n.STATUS_TIMESTAMP <= ' + @CutoffExpr + N' ' +
            N'ORDER BY n.STATUS_TIMESTAMP DESC, n.STATUS_LOG_INFO_ID DESC' +
        N') md ' +
        CASE WHEN EXISTS (SELECT 1 FROM #RemoteDbMachineTables rt WHERE rt.TblName = c.CleanIP + N'_SHOT')
             THEN N'OUTER APPLY (' +
                  N'SELECT TOP 1 CAST(ROUND(x.VALUE0, 2) AS decimal(10,2)) AS LiveCT, x.SHOT_DATETIME ' +
                  N'FROM [DB_MACHINE].[dbo].' + QUOTENAME(c.CleanIP + N'_SHOT') + N' x WITH (NOLOCK) ' +
                  N'WHERE x.VALUE0 BETWEEN 1 AND 1200 AND x.SHOT_DATETIME <= ' + @CutoffExpr + N' ' +
                  N'ORDER BY x.SHOT_DATETIME DESC' +
                  N') sh'
             ELSE N''
        END
    FROM #MachineCatalog c
    WHERE c.Vendor = N'JSW'
      AND c.CleanIP IS NOT NULL
      AND (@HasMachineFilter = 0 OR EXISTS (SELECT 1 FROM #RequestedMachines rm WHERE rm.IsValid = 1 AND rm.MachineCode = c.MachineCode))
      AND EXISTS (SELECT 1 FROM #RemoteDbMachineTables rt WHERE rt.TblName = c.CleanIP + N'_MCHSTS');

    -- 2B. Máy Sumitomo
    INSERT INTO #LiveQueries (SqlFrag)
    SELECT
        N'SELECT N' + QUOTENAME(c.MachineCode, '''') + N' AS MachineCode, N' + QUOTENAME(c.MachineName, '''') + N' AS MachineName, N''Sumitomo'' AS Vendor, ' +
        CASE WHEN EXISTS (SELECT 1 FROM #RemoteDb01MchlogTables rt WHERE rt.TblName = N'LG11_' + c.SumiPadId + N'MCHSTS')
             THEN N'CAST(st.STS AS int) AS LiveStatusCode, st.EVT_DATE AS LiveStatusTime, '
             ELSE N'CAST(NULL AS int) AS LiveStatusCode, CAST(NULL AS datetime) AS LiveStatusTime, '
        END +
        N'ic.MoldName AS LiveMoldRaw, ic.EVT_DATE AS LiveMoldTime, ' +
        CASE WHEN EXISTS (SELECT 1 FROM #RemoteDb01MchlogTables rt WHERE rt.TblName = N'LG09_' + c.SumiPadId + N'SHOT')
             THEN N'sh.LiveCT AS LiveShotCT, sh.EVT_DATE AS LiveShotTime '
             ELSE N'CAST(NULL AS decimal(10,2)) AS LiveShotCT, CAST(NULL AS datetime) AS LiveShotTime '
        END +
        N'FROM (SELECT 1 AS dummy) d ' +
        CASE WHEN EXISTS (SELECT 1 FROM #RemoteDb01MchlogTables rt WHERE rt.TblName = N'LG11_' + c.SumiPadId + N'MCHSTS')
             THEN N'OUTER APPLY (' +
                  N'SELECT TOP 1 s.STS, s.EVT_DATE ' +
                  N'FROM [DB01_MCHLOG].[dbo].' + QUOTENAME(N'LG11_' + c.SumiPadId + N'MCHSTS') + N' s WITH (NOLOCK) ' +
                  N'WHERE s.EVT_DATE <= ' + @CutoffExpr + N' ' +
                  N'ORDER BY s.EVT_DATE DESC, s.SSI DESC' +
                  N') st '
             ELSE N''
        END +
        N'OUTER APPLY (' +
            N'SELECT TOP 1 LTRIM(RTRIM(i.ICND_NAME)) AS MoldName, i.EVT_DATE ' +
            N'FROM [DB01_MCHLOG].[dbo].' + QUOTENAME(N'SM07_' + c.SumiPadId + N'ICND') + N' i WITH (NOLOCK) ' +
            N'WHERE i.ICND_NAME IS NOT NULL AND LTRIM(RTRIM(i.ICND_NAME)) <> N'''' AND i.EVT_DATE <= ' + @CutoffExpr + N' ' +
            N'ORDER BY i.EVT_DATE DESC, i.SSI DESC' +
        N') ic ' +
        CASE WHEN EXISTS (SELECT 1 FROM #RemoteDb01MchlogTables rt WHERE rt.TblName = N'LG09_' + c.SumiPadId + N'SHOT')
             THEN N'OUTER APPLY (' +
                  N'SELECT TOP 1 CAST(ROUND(x.CH01, 2) AS decimal(10,2)) AS LiveCT, x.EVT_DATE ' +
                  N'FROM [DB01_MCHLOG].[dbo].' + QUOTENAME(N'LG09_' + c.SumiPadId + N'SHOT') + N' x WITH (NOLOCK) ' +
                  N'WHERE x.CH01 BETWEEN 1 AND 1200 AND x.EVT_DATE <= ' + @CutoffExpr + N' ' +
                  N'ORDER BY x.EVT_DATE DESC, x.SSI DESC' +
                  N') sh'
             ELSE N''
        END
    FROM #MachineCatalog c
    WHERE c.Vendor = N'Sumitomo'
      AND c.SumiPadId IS NOT NULL
      AND (@HasMachineFilter = 0 OR EXISTS (SELECT 1 FROM #RequestedMachines rm WHERE rm.IsValid = 1 AND rm.MachineCode = c.MachineCode))
      AND EXISTS (SELECT 1 FROM #RemoteDb01MchlogTables rt WHERE rt.TblName = N'SM07_' + c.SumiPadId + N'ICND');

    IF EXISTS (SELECT 1 FROM #LiveQueries)
    BEGIN
        IF @SrvPrefix = N''
        BEGIN
            DECLARE @LocalLiveSql nvarchar(max) = STUFF((
                SELECT N' UNION ALL ' + SqlFrag FROM #LiveQueries ORDER BY Seq FOR XML PATH(''), TYPE
            ).value('.', 'nvarchar(max)'), 1, 11, N'');
            SET @LocalLiveSql = N'INSERT INTO #LiveMachine (MachineCode, MachineName, Vendor, LiveStatusCode, LiveStatusTime, LiveMoldRaw, LiveMoldTime, LiveShotCT, LiveShotTime) ' + @LocalLiveSql;
            EXEC (@LocalLiveSql);
        END
        ELSE
        BEGIN
            -- Chạy theo từng batch <= 3400 ký tự qua OPENQUERY([10.16.2.9], ...):
            -- 1 máy = đúng 1 OPENQUERY (~1-5ms), 40 máy = ~8 OPENQUERY nhỏ (~20-40ms), không bao giờ lỗi MSDTC!
            DECLARE @LqSeq int = 1, @LqMax int = (SELECT MAX(Seq) FROM #LiveQueries);
            DECLARE @ChunkSql nvarchar(max) = N'', @OneFrag nvarchar(max), @OqRun nvarchar(max);

            WHILE @LqSeq <= @LqMax
            BEGIN
                SELECT @OneFrag = SqlFrag FROM #LiveQueries WHERE Seq = @LqSeq;

                IF @ChunkSql <> N'' AND (LEN(@ChunkSql) + LEN(@OneFrag) + 12 > 3400)
                BEGIN
                    SET @OqRun = N'INSERT INTO #LiveMachine (MachineCode, MachineName, Vendor, LiveStatusCode, LiveStatusTime, LiveMoldRaw, LiveMoldTime, LiveShotCT, LiveShotTime) '
                               + N'SELECT * FROM OPENQUERY([10.16.2.9], ''' + REPLACE(@ChunkSql, N'''', N'''''') + N''');';
                    EXEC (@OqRun);
                    SET @ChunkSql = @OneFrag;
                END
                ELSE
                BEGIN
                    SET @ChunkSql = CASE WHEN @ChunkSql = N'' THEN @OneFrag ELSE @ChunkSql + N' UNION ALL ' + @OneFrag END;
                END;

                SET @LqSeq = @LqSeq + 1;
            END;

            IF @ChunkSql <> N''
            BEGIN
                SET @OqRun = N'INSERT INTO #LiveMachine (MachineCode, MachineName, Vendor, LiveStatusCode, LiveStatusTime, LiveMoldRaw, LiveMoldTime, LiveShotCT, LiveShotTime) '
                           + N'SELECT * FROM OPENQUERY([10.16.2.9], ''' + REPLACE(@ChunkSql, N'''', N'''''') + N''');';
                EXEC (@OqRun);
            END;
        END;
    END;

    -- (#DpSlots và #DandoryEvents đã được nạp 1 lần ở Bước 0A để không quét lặp bảng PLAN_DailyProduction!)

    -- =====================================================================================
    -- 5. Giải mã LiveMoldRaw -> (LivePartNo, LiveDieNo) cho cả mã chuẩn & mã rút gọn 4 ký tự
    -- =====================================================================================
    UPDATE lm
    SET
        lm.LivePartNo = resolved.PartNo,
        lm.LiveDieNo  = resolved.DieNo
    FROM #LiveMachine lm
    OUTER APPLY (
        SELECT CleanTok = REPLACE(REPLACE(REPLACE(
            CASE
                WHEN CHARINDEX(N' ', UPPER(LTRIM(RTRIM(ISNULL(lm.LiveMoldRaw, N''))))) > 1
                    THEN LEFT(UPPER(LTRIM(RTRIM(lm.LiveMoldRaw))), CHARINDEX(N' ', UPPER(LTRIM(RTRIM(lm.LiveMoldRaw)))) - 1)
                ELSE UPPER(LTRIM(RTRIM(ISNULL(lm.LiveMoldRaw, N''))))
            END,
            N'_', N'-'), N'.', N'-'), N'=', N'-')
    ) tok
    OUTER APPLY (
        SELECT
            DirectPartNo = CASE
                WHEN tok.CleanTok = N'' THEN NULL
                WHEN SUBSTRING(tok.CleanTok, 4, 1) = N'-' AND LEN(tok.CleanTok) >= 8 AND LEFT(tok.CleanTok, 3) LIKE N'[A-Z][A-Z][0-9]'
                    THEN LEFT(tok.CleanTok, 8)
                WHEN CHARINDEX(N'-', tok.CleanTok) = 5 AND LEN(tok.CleanTok) >= 8 AND LEFT(tok.CleanTok, 3) LIKE N'[A-Z][A-Z][0-9]'
                    THEN LEFT(tok.CleanTok, 3) + N'-' + SUBSTRING(tok.CleanTok, 4, 1) + SUBSTRING(tok.CleanTok, 6, 3)
                ELSE NULL
            END,
            DirectDieNo = CASE
                WHEN SUBSTRING(tok.CleanTok, 4, 1) = N'-' AND LEN(tok.CleanTok) > 8 AND LEFT(tok.CleanTok, 3) LIKE N'[A-Z][A-Z][0-9]'
                    THEN NULLIF(LTRIM(CASE WHEN SUBSTRING(tok.CleanTok, 9, 1) = N'-' THEN SUBSTRING(tok.CleanTok, 10, 30) ELSE SUBSTRING(tok.CleanTok, 9, 30) END), N'')
                WHEN CHARINDEX(N'-', tok.CleanTok) = 5 AND LEN(tok.CleanTok) > 8 AND LEFT(tok.CleanTok, 3) LIKE N'[A-Z][A-Z][0-9]'
                    THEN NULLIF(LTRIM(CASE WHEN SUBSTRING(tok.CleanTok, 9, 1) = N'-' THEN SUBSTRING(tok.CleanTok, 10, 30) ELSE SUBSTRING(tok.CleanTok, 9, 30) END), N'')
                ELSE NULL
            END,
            ShortPrefix4 = CASE
                WHEN NOT (
                         (SUBSTRING(tok.CleanTok, 4, 1) = N'-' OR CHARINDEX(N'-', tok.CleanTok) = 5)
                         AND LEN(tok.CleanTok) >= 8
                         AND LEFT(tok.CleanTok, 3) LIKE N'[A-Z][A-Z][0-9]'
                     )
                     AND LEN(tok.CleanTok) >= 4
                     AND LEFT(tok.CleanTok, 4) NOT LIKE N'%[^A-Z0-9]%'
                    THEN LEFT(tok.CleanTok, 4)
                ELSE NULL
            END,
            ShortDieNo = CASE
                WHEN NOT (
                         (SUBSTRING(tok.CleanTok, 4, 1) = N'-' OR CHARINDEX(N'-', tok.CleanTok) = 5)
                         AND LEN(tok.CleanTok) >= 8
                         AND LEFT(tok.CleanTok, 3) LIKE N'[A-Z][A-Z][0-9]'
                     )
                     AND LEN(tok.CleanTok) > 4
                     AND LEFT(tok.CleanTok, 4) NOT LIKE N'%[^A-Z0-9]%'
                    THEN NULLIF(LTRIM(CASE WHEN SUBSTRING(tok.CleanTok, 5, 1) = N'-' THEN SUBSTRING(tok.CleanTok, 6, 30) ELSE SUBSTRING(tok.CleanTok, 5, 30) END), N'')
                ELSE NULL
            END
    ) parsed
    OUTER APPLY (
        SELECT TOP 1 cand.PartNo
        FROM (
            SELECT LEFT(REPLACE(REPLACE(dp.RawMasp, N'_', N'-'), N'.', N'-'), 8) AS PartNo, 1 AS Prio
            FROM #DpSlots dp
            WHERE parsed.ShortPrefix4 IS NOT NULL
              AND dp.MachineCode = lm.MachineCode
              AND dp.RawMasp IS NOT NULL
              AND LEN(dp.RawMasp) >= 8
              AND SUBSTRING(REPLACE(REPLACE(dp.RawMasp, N'_', N'-'), N'.', N'-'), 5, 4) = parsed.ShortPrefix4
            UNION ALL
            SELECT LEFT(REPLACE(REPLACE(de.RawMoldDown, N'_', N'-'), N'.', N'-'), 8) AS PartNo, 1 AS Prio
            FROM #DandoryEvents de
            WHERE parsed.ShortPrefix4 IS NOT NULL
              AND de.MachineCode = lm.MachineCode
              AND de.RawMoldDown IS NOT NULL
              AND LEN(de.RawMoldDown) >= 8
              AND SUBSTRING(REPLACE(REPLACE(de.RawMoldDown, N'_', N'-'), N'.', N'-'), 5, 4) = parsed.ShortPrefix4
            UNION ALL
            SELECT LEFT(REPLACE(REPLACE(de.RawMoldUp, N'_', N'-'), N'.', N'-'), 8) AS PartNo, 1 AS Prio
            FROM #DandoryEvents de
            WHERE parsed.ShortPrefix4 IS NOT NULL
              AND de.MachineCode = lm.MachineCode
              AND de.RawMoldUp IS NOT NULL
              AND LEN(de.RawMoldUp) >= 8
              AND SUBSTRING(REPLACE(REPLACE(de.RawMoldUp, N'_', N'-'), N'.', N'-'), 5, 4) = parsed.ShortPrefix4
            UNION ALL
            SELECT mm.PartNo, 2 AS Prio
            FROM #MatMaster mm
            WHERE parsed.ShortPrefix4 IS NOT NULL
              AND mm.Short4 = parsed.ShortPrefix4
        ) cand
        ORDER BY cand.Prio ASC, cand.PartNo ASC
    ) shMatch
    OUTER APPLY (
        SELECT
            PartNo = COALESCE(parsed.DirectPartNo, shMatch.PartNo),
            DieNo  = CASE
                WHEN parsed.DirectPartNo IS NOT NULL THEN parsed.DirectDieNo
                WHEN shMatch.PartNo IS NOT NULL      THEN parsed.ShortDieNo
                ELSE NULL
            END
    ) resolved
    WHERE lm.LiveMoldRaw IS NOT NULL;

    -- =====================================================================================
    -- 6. Xây dựng Timeline giờ chạy [SegStart, SegEnd) cho toàn bộ nhà máy trong [08:00, 08:00+1)
    -- =====================================================================================
    IF OBJECT_ID('tempdb..#TimelineSegments') IS NOT NULL DROP TABLE #TimelineSegments;

    CREATE TABLE #TimelineSegments (
        SegId          int IDENTITY(1,1) PRIMARY KEY,
        MachineCode    nvarchar(20)  NOT NULL,
        SegStart       datetime      NOT NULL,
        SegEnd         datetime      NOT NULL,
        RawMold        nvarchar(50)  NOT NULL,
        PartNo         nvarchar(50)  NOT NULL,
        DieNo          nvarchar(50)  NULL,
        DpCT           decimal(10,2) NULL,
        TimelineSource nvarchar(30)  NOT NULL
    );

    -- 6A. Máy KHÔNG có lịch thay khuôn PLAN_Dandory ngày @Ngay
    INSERT INTO #TimelineSegments (MachineCode, SegStart, SegEnd, RawMold, PartNo, DieNo, DpCT, TimelineSource)
    SELECT
        dp.MachineCode,
        dp.SlotStart,
        dp.SlotEnd,
        dp.RawMasp,
        p.PartNo,
        p.DieNo,
        dp.DpCT,
        N'PLAN_DAILY'
    FROM #DpSlots dp
    CROSS APPLY (
        SELECT CleanCode = REPLACE(REPLACE(REPLACE(dp.RawMasp, N'_', N'-'), N'.', N'-'), N'=', N'-')
    ) c
    CROSS APPLY (
        SELECT
            PartNo = CASE
                WHEN CHARINDEX(N'-', c.CleanCode) = 5 AND LEN(c.CleanCode) >= 8 AND LEFT(c.CleanCode, 3) LIKE N'[A-Z][A-Z][0-9]'
                    THEN LEFT(c.CleanCode, 3) + N'-' + SUBSTRING(c.CleanCode, 4, 1) + SUBSTRING(c.CleanCode, 6, 3)
                WHEN LEN(c.CleanCode) >= 8 THEN LEFT(c.CleanCode, 8)
                ELSE c.CleanCode
            END,
            DieNo = CASE
                WHEN LEN(c.CleanCode) > 8
                    THEN NULLIF(LTRIM(CASE WHEN SUBSTRING(c.CleanCode, 9, 1) = N'-' THEN SUBSTRING(c.CleanCode, 10, 30) ELSE SUBSTRING(c.CleanCode, 9, 30) END), N'')
                ELSE NULL
            END
    ) p
    WHERE dp.RawMasp IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM #DandoryEvents de WHERE de.MachineCode = dp.MachineCode);

    -- 6B. Máy CÓ lịch thay khuôn PLAN_Dandory ngày @Ngay (status <> 1)
    ;WITH DandoryWindows AS (
        SELECT
            de.MachineCode,
            0 AS WinSeq,
            de.EventCount,
            @DayStart AS WinStart,
            de.PlanChangeTime AS WinEnd,
            de.RawMoldDown AS WinMold
        FROM #DandoryEvents de
        WHERE de.EventSeq = 1
          AND de.PlanChangeTime > @DayStart

        UNION ALL

        SELECT
            d1.MachineCode,
            d1.EventSeq AS WinSeq,
            d1.EventCount,
            d1.PlanChangeTime AS WinStart,
            ISNULL(d2.PlanChangeTime, @DayEnd) AS WinEnd,
            d1.RawMoldUp AS WinMold
        FROM #DandoryEvents d1
        LEFT JOIN #DandoryEvents d2
            ON d2.MachineCode = d1.MachineCode
           AND d2.EventSeq = d1.EventSeq + 1
        WHERE ISNULL(d2.PlanChangeTime, @DayEnd) > d1.PlanChangeTime
    ),
    IntersectedWindows AS (
        SELECT
            w.MachineCode,
            CASE WHEN w.WinStart > dp.SlotStart THEN w.WinStart ELSE dp.SlotStart END AS SegStart,
            CASE WHEN w.WinEnd   < dp.SlotEnd   THEN w.WinEnd   ELSE dp.SlotEnd   END AS SegEnd,
            COALESCE(w.WinMold, CASE WHEN w.WinSeq = 0 THEN dp.RawMasp ELSE NULL END) AS EffMold,
            dp.DpCT
        FROM DandoryWindows w
        INNER JOIN #DpSlots dp
            ON dp.MachineCode = w.MachineCode
           AND dp.SlotStart < w.WinEnd
           AND dp.SlotEnd   > w.WinStart
        WHERE (
            dp.RawMasp IS NOT NULL
            OR (w.WinSeq > 0 AND w.WinSeq < w.EventCount AND w.WinMold IS NOT NULL)
            OR (
                w.WinSeq = w.EventCount
                AND w.WinMold IS NOT NULL
                AND NOT EXISTS (
                    SELECT 1
                    FROM #DpSlots dpchk
                    WHERE dpchk.MachineCode = w.MachineCode
                      AND dpchk.SlotStart < w.WinEnd
                      AND dpchk.SlotEnd   > w.WinStart
                      AND dpchk.RawMasp IS NOT NULL
                )
            )
        )

        UNION ALL

        SELECT
            w.MachineCode,
            w.WinStart AS SegStart,
            w.WinEnd   AS SegEnd,
            w.WinMold  AS EffMold,
            CAST(NULL AS decimal(10,2)) AS DpCT
        FROM DandoryWindows w
        WHERE NOT EXISTS (SELECT 1 FROM #DpSlots dp WHERE dp.MachineCode = w.MachineCode)
    )
    INSERT INTO #TimelineSegments (MachineCode, SegStart, SegEnd, RawMold, PartNo, DieNo, DpCT, TimelineSource)
    SELECT
        iw.MachineCode,
        iw.SegStart,
        iw.SegEnd,
        iw.EffMold,
        p.PartNo,
        p.DieNo,
        iw.DpCT,
        N'PLAN_DANDORY'
    FROM IntersectedWindows iw
    CROSS APPLY (
        SELECT CleanCode = REPLACE(REPLACE(REPLACE(iw.EffMold, N'_', N'-'), N'.', N'-'), N'=', N'-')
    ) c
    CROSS APPLY (
        SELECT
            PartNo = CASE
                WHEN CHARINDEX(N'-', c.CleanCode) = 5 AND LEN(c.CleanCode) >= 8 AND LEFT(c.CleanCode, 3) LIKE N'[A-Z][A-Z][0-9]'
                    THEN LEFT(c.CleanCode, 3) + N'-' + SUBSTRING(c.CleanCode, 4, 1) + SUBSTRING(c.CleanCode, 6, 3)
                WHEN LEN(c.CleanCode) >= 8 THEN LEFT(c.CleanCode, 8)
                ELSE c.CleanCode
            END,
            DieNo = CASE
                WHEN LEN(c.CleanCode) > 8
                    THEN NULLIF(LTRIM(CASE WHEN SUBSTRING(c.CleanCode, 9, 1) = N'-' THEN SUBSTRING(c.CleanCode, 10, 30) ELSE SUBSTRING(c.CleanCode, 9, 30) END), N'')
                ELSE NULL
            END
    ) p
    WHERE iw.EffMold IS NOT NULL
      AND iw.SegEnd > iw.SegStart;

    -- 6C. Kết hợp máy đang chạy thực tế ngoài kế hoạch (LIVE_UNPLANNED / LIVE_OVERRIDE)
    INSERT INTO #TimelineSegments (MachineCode, SegStart, SegEnd, RawMold, PartNo, DieNo, DpCT, TimelineSource)
    SELECT
        lm.MachineCode,
        CASE
            WHEN lm.LiveMoldTime > gap.PrevEnd AND lm.LiveMoldTime < gap.NextStart THEN lm.LiveMoldTime
            ELSE gap.PrevEnd
        END AS SegStart,
        gap.NextStart AS SegEnd,
        ISNULL(lm.LiveMoldRaw, lm.LivePartNo) AS RawMold,
        lm.LivePartNo,
        lm.LiveDieNo,
        CAST(NULL AS decimal(10,2)) AS DpCT,
        N'LIVE_UNPLANNED'
    FROM #LiveMachine lm
    INNER JOIN #MatMaster mm ON mm.PartNo = lm.LivePartNo
    CROSS APPLY (
        SELECT RefTime = COALESCE(
            CASE WHEN lm.LiveShotTime >= @DayStart AND lm.LiveShotTime < @DayEnd AND lm.LiveShotTime <= @CutoffTime THEN lm.LiveShotTime END,
            CASE WHEN lm.LiveMoldTime >= @DayStart AND lm.LiveMoldTime < @DayEnd AND lm.LiveMoldTime <= @CutoffTime THEN lm.LiveMoldTime END
        )
    ) rt
    CROSS APPLY (
        SELECT
            PrevEnd = ISNULL((
                SELECT MAX(ts.SegEnd)
                FROM #TimelineSegments ts
                WHERE ts.MachineCode = lm.MachineCode AND ts.SegEnd <= rt.RefTime
            ), @DayStart),
            NextStart = ISNULL((
                SELECT MIN(ts.SegStart)
                FROM #TimelineSegments ts
                WHERE ts.MachineCode = lm.MachineCode AND ts.SegStart > rt.RefTime
            ), @DayEnd)
    ) gap
    WHERE rt.RefTime IS NOT NULL
      AND gap.NextStart > gap.PrevEnd
      AND NOT EXISTS (
          SELECT 1
          FROM #TimelineSegments ts
          WHERE ts.MachineCode = lm.MachineCode
            AND rt.RefTime >= ts.SegStart
            AND rt.RefTime < ts.SegEnd
      );

    IF @Now >= @DayStart AND @Now < @DayEnd
    BEGIN
        ;WITH MismatchedNow AS (
            SELECT
                ts.SegId,
                ts.MachineCode,
                ts.SegStart,
                ts.SegEnd,
                CASE
                    WHEN lm.LiveMoldTime > ts.SegStart AND lm.LiveMoldTime <= @Now THEN lm.LiveMoldTime
                    ELSE @Now
                END AS SplitTime,
                ISNULL(lm.LiveMoldRaw, lm.LivePartNo) AS LiveRawMold,
                lm.LivePartNo,
                lm.LiveDieNo
            FROM #TimelineSegments ts
            INNER JOIN #LiveMachine lm ON lm.MachineCode = ts.MachineCode
            INNER JOIN #MatMaster mm ON mm.PartNo = lm.LivePartNo
            WHERE @Now >= ts.SegStart AND @Now < ts.SegEnd
              AND lm.LivePartNo <> ts.PartNo
              AND lm.LiveShotTime IS NOT NULL
              AND lm.LiveShotTime >= DATEADD(HOUR, -2, @Now)
              AND lm.LiveShotTime <= @Now
        )
        SELECT * INTO #LiveSplits FROM MismatchedNow WHERE SplitTime < SegEnd;

        DELETE ts
        FROM #TimelineSegments ts
        INNER JOIN #LiveSplits ls ON ls.SegId = ts.SegId
        WHERE ls.SplitTime <= ts.SegStart;

        UPDATE ts
        SET ts.SegEnd = ls.SplitTime
        FROM #TimelineSegments ts
        INNER JOIN #LiveSplits ls ON ls.SegId = ts.SegId
        WHERE ls.SplitTime > ts.SegStart;

        INSERT INTO #TimelineSegments (MachineCode, SegStart, SegEnd, RawMold, PartNo, DieNo, DpCT, TimelineSource)
        SELECT
            ls.MachineCode,
            ls.SplitTime,
            ls.SegEnd,
            ls.LiveRawMold,
            ls.LivePartNo,
            ls.LiveDieNo,
            CAST(NULL AS decimal(10,2)),
            N'LIVE_OVERRIDE'
        FROM #LiveSplits ls;

        DROP TABLE #LiveSplits;
    END;

    -- Tổng hợp danh sách toàn nhà máy theo từng PartNo & theo từng MachineCode (để cảnh báo khi truyền nhầm máy!)
    IF OBJECT_ID('tempdb..#FactoryPartMachines') IS NOT NULL DROP TABLE #FactoryPartMachines;

    SELECT
        MachineCode,
        PartNo,
        CAST(ROUND(SUM(DATEDIFF(SECOND, SegStart, SegEnd)) / 3600.0, 2) AS decimal(10,2)) AS MachineHours
    INTO #FactoryPartMachines
    FROM #TimelineSegments
    GROUP BY MachineCode, PartNo;

    -- =====================================================================================
    -- 7. Áp dụng bộ lọc @May và @PartNo vào #MachinePartPlan
    -- =====================================================================================
    IF OBJECT_ID('tempdb..#MachinePartPlan') IS NOT NULL DROP TABLE #MachinePartPlan;

    SELECT
        ts.MachineCode,
        ts.PartNo,
        NULLIF(MAX(ISNULL(ts.DieNo, N'')), N'') AS DieNo,
        NULLIF(MAX(ISNULL(ts.RawMold, N'')), N'') AS MoldCode,
        MIN(ts.SegStart) AS FirstStart,
        MAX(ts.SegEnd) AS LastEnd,
        CAST(SUM(DATEDIFF(SECOND, ts.SegStart, ts.SegEnd)) / 3600.0 AS decimal(10,4)) AS RunHours,
        NULLIF(MAX(ISNULL(ts.DpCT, -1)), -1) AS DpCT,
        STUFF((
            SELECT DISTINCT N'+' + t2.TimelineSource
            FROM #TimelineSegments t2
            WHERE t2.MachineCode = ts.MachineCode AND t2.PartNo = ts.PartNo
            FOR XML PATH('')
        ), 1, 1, N'') AS PlanSources
    INTO #MachinePartPlan
    FROM #TimelineSegments ts
    WHERE (
          @FilterPartNo IS NULL
          OR EXISTS (
              SELECT 1
              FROM #FactoryPartMachines fpm
              WHERE fpm.MachineCode = ts.MachineCode
                AND fpm.PartNo = @FilterPartNo
          )
      )
      AND (
          @HasMachineFilter = 0
          OR EXISTS (SELECT 1 FROM #RequestedMachines rm WHERE rm.IsValid = 1 AND rm.MachineCode = ts.MachineCode)
      )
    GROUP BY ts.MachineCode, ts.PartNo;

    IF OBJECT_ID('tempdb..#NeedParts') IS NOT NULL DROP TABLE #NeedParts;
    SELECT DISTINCT PartNo INTO #NeedParts FROM #MachinePartPlan;

    IF @FilterPartNo IS NOT NULL AND NOT EXISTS (SELECT 1 FROM #NeedParts WHERE PartNo = @FilterPartNo)
        INSERT INTO #NeedParts (PartNo) VALUES (@FilterPartNo);

    -- Tổng hợp tồn kho khả dụng & gợi ý Pallet FIFO CHỈ cho các PartNo trong #NeedParts (1-2 Part thay vì 244 Part -> < 1ms!)
    IF OBJECT_ID('tempdb..#PartStockSummary') IS NOT NULL DROP TABLE #PartStockSummary;

    CREATE TABLE #PartStockSummary (
        PartNo           nvarchar(50)  NOT NULL PRIMARY KEY,
        StockAvailableKg decimal(12,2) NOT NULL,
        StockPalletCount int           NOT NULL,
        NextFifoPallet   nvarchar(200) NULL
    );

    ;WITH MatchedPallets AS (
        SELECT DISTINCT
            np.PartNo,
            sp.PalletId,
            sp.StockKg,
            sp.Location,
            sp.Fifo,
            sp.IsReadyOnRack
        FROM #NeedParts np
        INNER JOIN #PartApprovedResins par ON par.PartNo = np.PartNo
        INNER JOIN #StockPallets sp ON sp.StockKg > 0
            AND (
                (sp.OrderCode IS NOT NULL AND par.OrderCode = sp.OrderCode)
                OR (sp.OrderCode IS NULL AND sp.NormGrade <> N'' AND par.NormGrade = sp.NormGrade AND par.NormColor = sp.NormColor)
            )
    ),
    RankedPallets AS (
        SELECT
            PartNo,
            PalletId,
            StockKg,
            Location,
            Fifo,
            ROW_NUMBER() OVER (PARTITION BY PartNo ORDER BY IsReadyOnRack DESC, Fifo ASC, PalletId ASC) AS rn
        FROM MatchedPallets
    )
    INSERT INTO #PartStockSummary (PartNo, StockAvailableKg, StockPalletCount, NextFifoPallet)
    SELECT
        np.PartNo,
        ISNULL(CAST(ROUND(SUM(rp.StockKg), 2) AS decimal(12,2)), 0.00) AS StockAvailableKg,
        COUNT(rp.PalletId) AS StockPalletCount,
        MAX(CASE WHEN rp.rn = 1 THEN
            rp.PalletId + N' (' + CAST(CAST(ROUND(rp.StockKg, 0) AS int) AS nvarchar(20))
            + N'kg @ ' + ISNULL(rp.Location, N'NO_LOC')
            + N', FIFO#' + CAST(rp.Fifo AS nvarchar(20)) + N')'
        END) AS NextFifoPallet
    FROM #NeedParts np
    LEFT JOIN RankedPallets rp ON rp.PartNo = np.PartNo
    GROUP BY np.PartNo;

    DECLARE @MinBcsxId int = ISNULL((
        SELECT MAX(id) - 60000 FROM [QUALITY_CONTROL_SYS_3_0].[dbo].[PLAN_BCSX_OK] WITH (NOLOCK)
    ), 0);

    IF OBJECT_ID('tempdb..#BcsxCache') IS NOT NULL DROP TABLE #BcsxCache;

    SELECT
        b.id,
        UPPER(LTRIM(RTRIM(ISNULL(b.may, N'')))) AS MachineCode,
        UPPER(LTRIM(RTRIM(ISNULL(b.masp, N'')))) AS PartNo,
        UPPER(LTRIM(RTRIM(ISNULL(b.makhuon, N'')))) AS DieNo,
        CAST(ROUND(b.ct, 2) AS decimal(10,2)) AS ActualCT,
        b.cavity AS ActualCavity
    INTO #BcsxCache
    FROM [QUALITY_CONTROL_SYS_3_0].[dbo].[PLAN_BCSX_OK] b WITH (NOLOCK)
    INNER JOIN #NeedParts np ON UPPER(LTRIM(RTRIM(b.masp))) = np.PartNo
    WHERE b.id >= @MinBcsxId
      AND b.okqty > 0
      AND b.ct > 0;

    -- =====================================================================================
    -- 8. Tính toán chi tiết định mức nhựa cho từng (MachineCode, PartNo)
    -- =====================================================================================
    IF OBJECT_ID('tempdb..#MachineCalc') IS NOT NULL DROP TABLE #MachineCalc;

    SELECT
        mp.PartNo,
        dpName.PartName,
        mp.MachineCode,
        ISNULL(cat.MachineName, mp.MachineCode) AS MachineName,
        ISNULL(cat.Vendor, ISNULL(lm.Vendor, N'')) AS MachineVendor,
        mp.MoldCode,
        mp.DieNo,
        mp.FirstStart,
        mp.LastEnd,
        CAST(ROUND(mp.RunHours, 2) AS decimal(10,2)) AS RunHours,
        mp.RunHours AS ExactRunHours,
        mp.PlanSources,
        lm.LiveMoldRaw AS LiveMachineMold,
        lm.LivePartNo AS LiveMachinePartNo,
        CASE WHEN lm.LivePartNo = mp.PartNo THEN 1 ELSE 0 END AS IsRunningOnMachineNow,
        mm.Grade,
        mm.Color,
        mm.OrderCode,
        mm.AllApprovedMaterials,
        eff.EffCT,
        eff.CTSource,
        eff.EffCavity,
        eff.EffTotalPartWeightGr,
        CAST(eff.EffTotalPartWeightGr * eff.EffCavity AS decimal(18,4)) AS ShotWeightGr,
        calc.PlannedShots,
        calc.PlannedPcs,
        calc.CalculatedKg
    INTO #MachineCalc
    FROM #MachinePartPlan mp
    LEFT JOIN #MachineCatalog cat ON cat.MachineCode = mp.MachineCode
    LEFT JOIN #MatMaster mm ON mm.PartNo = mp.PartNo
    LEFT JOIN #LiveMachine lm ON lm.MachineCode = mp.MachineCode
    OUTER APPLY (
        SELECT TOP 1 srcName.PartName
        FROM (
            SELECT d.Tensp AS PartName, 1 AS Prio
            FROM #DpSlots d
            WHERE d.RawMasp IS NOT NULL AND d.Tensp IS NOT NULL
              AND LEFT(REPLACE(REPLACE(d.RawMasp, N'_', N'-'), N'.', N'-'), 8) = mp.PartNo
            UNION ALL
            SELECT de.NameMoldDown AS PartName, 2 AS Prio
            FROM #DandoryEvents de
            WHERE de.RawMoldDown IS NOT NULL AND de.NameMoldDown IS NOT NULL
              AND LEFT(REPLACE(REPLACE(de.RawMoldDown, N'_', N'-'), N'.', N'-'), 8) = mp.PartNo
            UNION ALL
            SELECT de.NameMoldUp AS PartName, 2 AS Prio
            FROM #DandoryEvents de
            WHERE de.RawMoldUp IS NOT NULL AND de.NameMoldUp IS NOT NULL
              AND LEFT(REPLACE(REPLACE(de.RawMoldUp, N'_', N'-'), N'.', N'-'), 8) = mp.PartNo
            UNION ALL
            SELECT NULLIF(LTRIM(RTRIM(pm.Part_name)), N'') AS PartName, 3 AS Prio
            FROM [QUALITY_CONTROL_SYS_3_0].[dbo].[tb_Part_master] pm WITH (NOLOCK)
            WHERE UPPER(LTRIM(RTRIM(pm.Part_no))) = mp.PartNo
              AND LTRIM(RTRIM(ISNULL(pm.Part_name, N''))) <> N''
        ) srcName
        ORDER BY srcName.Prio ASC
    ) dpName
    OUTER APPLY (
        SELECT TOP 1
            CAST(ROUND(f.Cycle_time, 2) AS decimal(10,2)) AS FaCT,
            NULLIF(f.Socavity, 0) AS FaCavity
        FROM [QUALITY_CONTROL_SYS_3_0].[dbo].[FA-TVP] f WITH (NOLOCK)
        LEFT JOIN [QUALITY_CONTROL_SYS_3_0].[dbo].[IMM] immFa WITH (NOLOCK) ON immFa.Mayduc = f.Mayduc
        LEFT JOIN [QUALITY_CONTROL_SYS_3_0].[dbo].[IMM] immPlan WITH (NOLOCK) ON immPlan.Mayduc = mp.MachineCode
        WHERE f.Cycle_time > 0
          AND UPPER(LTRIM(RTRIM(f.Part_no))) = mp.PartNo
          AND (
              mp.DieNo IS NULL
              OR UPPER(LTRIM(RTRIM(ISNULL(f.Die_no, N'')))) = mp.DieNo
              OR REPLACE(REPLACE(REPLACE(REPLACE(UPPER(ISNULL(f.Die_no, N'')), N'-', N''), N' ', N''), N'1VN', N''), N'VN', N'')
                 = REPLACE(REPLACE(REPLACE(REPLACE(UPPER(mp.DieNo), N'-', N''), N' ', N''), N'1VN', N''), N'VN', N'')
          )
        ORDER BY
            CASE WHEN UPPER(LTRIM(RTRIM(ISNULL(f.Ketqua, N'')))) = N'OK' THEN 0 ELSE 1 END,
            CASE WHEN UPPER(LTRIM(RTRIM(ISNULL(f.Mayduc, N'')))) = mp.MachineCode THEN 1
                 WHEN immFa.NhomENG IS NOT NULL AND immFa.NhomENG = immPlan.NhomENG THEN 2
                 ELSE 3 END,
            f.Ngay_gui DESC,
            f.Id DESC
    ) faExact
    OUTER APPLY (
        SELECT TOP 1
            CAST(ROUND(f2.Cycle_time, 2) AS decimal(10,2)) AS FaCT,
            NULLIF(f2.Socavity, 0) AS FaCavity
        FROM [QUALITY_CONTROL_SYS_3_0].[dbo].[FA-TVP] f2 WITH (NOLOCK)
        WHERE faExact.FaCT IS NULL
          AND f2.Cycle_time > 0
          AND UPPER(LTRIM(RTRIM(f2.Part_no))) = mp.PartNo
        ORDER BY
            CASE WHEN UPPER(LTRIM(RTRIM(ISNULL(f2.Ketqua, N'')))) = N'OK' THEN 0 ELSE 1 END,
            CASE WHEN UPPER(LTRIM(RTRIM(ISNULL(f2.Mayduc, N'')))) = mp.MachineCode THEN 1 ELSE 2 END,
            f2.Ngay_gui DESC,
            f2.Id DESC
    ) faAny
    OUTER APPLY (
        SELECT TOP 1
            b.ActualCT,
            NULLIF(b.ActualCavity, 0) AS ActualCavity
        FROM #BcsxCache b
        WHERE b.PartNo = mp.PartNo
        ORDER BY
            CASE
                WHEN b.MachineCode = mp.MachineCode AND (mp.DieNo IS NULL OR b.DieNo = mp.DieNo) THEN 1
                WHEN mp.DieNo IS NOT NULL AND b.DieNo = mp.DieNo THEN 2
                WHEN b.MachineCode = mp.MachineCode THEN 3
                ELSE 4
            END,
            b.id DESC
    ) bcsx
    CROSS APPLY (
        SELECT
            EffCT = COALESCE(
                mp.DpCT,
                faExact.FaCT,
                faAny.FaCT,
                bcsx.ActualCT,
                CASE WHEN lm.LivePartNo = mp.PartNo THEN lm.LiveShotCT ELSE NULL END
            ),
            CTSource = CASE
                WHEN mp.DpCT IS NOT NULL THEN N'PLAN_DAILY_CT'
                WHEN COALESCE(faExact.FaCT, faAny.FaCT) IS NOT NULL THEN N'FA-TVP'
                WHEN bcsx.ActualCT IS NOT NULL THEN N'PLAN_BCSX_OK'
                WHEN lm.LivePartNo = mp.PartNo AND lm.LiveShotCT IS NOT NULL THEN N'LIVE_MACHINE_SHOT'
                ELSE N'MISSING_CT'
            END,
            EffCavity = COALESCE(
                NULLIF(mm.CavityPerShot, 0),
                faExact.FaCavity,
                faAny.FaCavity,
                bcsx.ActualCavity,
                1
            )
    ) ctPick
    CROSS APPLY (
        SELECT
            EffCT     = ctPick.EffCT,
            CTSource  = ctPick.CTSource,
            EffCavity = ctPick.EffCavity,
            EffTotalPartWeightGr = CAST(CASE
                WHEN ISNULL(mm.TotalPartWeightGr, 0) > 0
                    THEN mm.TotalPartWeightGr
                WHEN ISNULL(mm.PartWeightGr, 0) > 0
                    THEN mm.PartWeightGr
                         + (ISNULL(mm.RunnerWeightGr, 0) * ISNULL(NULLIF(mm.RunnerQty, 0), 1))
                           / CAST(ctPick.EffCavity AS decimal(18,4))
                ELSE 0.0
            END AS decimal(18,4))
    ) eff
    CROSS APPLY (
        SELECT
            PlannedShots = CAST(CASE
                WHEN ISNULL(eff.EffCT, 0) > 0 AND mp.RunHours > 0
                    THEN (mp.RunHours * 3600.0) / eff.EffCT
                ELSE 0.0
            END AS decimal(18,2)),
            PlannedPcs = CAST(CASE
                WHEN ISNULL(eff.EffCT, 0) > 0 AND mp.RunHours > 0
                    THEN ((mp.RunHours * 3600.0) / eff.EffCT) * eff.EffCavity
                ELSE 0.0
            END AS decimal(18,2)),
            CalculatedKg = CAST(CASE
                WHEN ISNULL(eff.EffCT, 0) > 0 AND mp.RunHours > 0 AND eff.EffTotalPartWeightGr > 0
                    THEN (((mp.RunHours * 3600.0) / eff.EffCT) * eff.EffCavity * eff.EffTotalPartWeightGr) / 1000.0
                ELSE 0.0
            END AS decimal(18,4))
    ) calc;

    -- =====================================================================================
    -- 8B. Phân bổ nhựa đã lấy hôm nay (#TankHistoryToday) vào từng dòng #MachineCalc
    --     theo trình tự thời gian chạy FirstStart (không cộng trùng khi 2 Part chung nhựa trên 1 máy!)
    -- =====================================================================================
    ALTER TABLE #MachineCalc ADD
        IssuedTodayCount int           NOT NULL DEFAULT(0),
        IssuedTodayKg    decimal(12,2) NOT NULL DEFAULT(0.00);

    IF EXISTS (SELECT 1 FROM #TankHistoryToday) AND EXISTS (SELECT 1 FROM #MachineCalc)
    BEGIN
        ;WITH HisPoolKeys AS (
            SELECT
                th.HisId,
                th.MachineCode,
                th.QtyKg,
                STUFF((
                    SELECT N'|' + mc.PartNo
                    FROM #MachineCalc mc
                    WHERE mc.MachineCode = th.MachineCode
                      AND EXISTS (
                          SELECT 1
                          FROM #PartApprovedResins par
                          WHERE par.PartNo = mc.PartNo
                            AND (
                                (th.OrderCode IS NOT NULL AND par.OrderCode = th.OrderCode)
                                OR (
                                    th.OrderCode IS NULL
                                    AND th.NormGrade <> N''
                                    AND par.NormGrade = th.NormGrade
                                    AND (par.NormColor = th.NormColor OR (th.NormColor <> N'' AND CHARINDEX(th.NormColor, par.NormColor) > 0))
                                )
                            )
                      )
                    ORDER BY mc.FirstStart ASC, mc.PartNo ASC
                    FOR XML PATH('')
                ), 1, 1, N'') AS PoolKey
            FROM #TankHistoryToday th
        ),
        AggPools AS (
            SELECT
                MachineCode,
                PoolKey,
                COUNT(*) AS PoolCount,
                CAST(ROUND(SUM(QtyKg), 2) AS decimal(12,2)) AS PoolKg
            FROM HisPoolKeys
            WHERE PoolKey IS NOT NULL AND PoolKey <> N''
            GROUP BY MachineCode, PoolKey
        ),
        PoolMembers AS (
            SELECT
                ap.MachineCode,
                ap.PoolKey,
                ap.PoolCount,
                ap.PoolKg,
                mc.PartNo,
                CAST(ROUND(mc.CalculatedKg, 2) AS decimal(12,2)) AS PartCalcKg,
                ROW_NUMBER() OVER (PARTITION BY ap.MachineCode, ap.PoolKey ORDER BY mc.FirstStart ASC, mc.PartNo ASC) AS Seq,
                COUNT(*) OVER (PARTITION BY ap.MachineCode, ap.PoolKey) AS MemberCount
            FROM AggPools ap
            INNER JOIN #MachineCalc mc
                ON mc.MachineCode = ap.MachineCode
               AND CHARINDEX(N'|' + mc.PartNo + N'|', N'|' + ap.PoolKey + N'|') > 0
        ),
        PoolAllocated AS (
            SELECT
                pm.MachineCode,
                pm.PartNo,
                pm.PoolCount,
                pm.PoolKg,
                pm.PartCalcKg,
                pm.Seq,
                pm.MemberCount,
                ISNULL(SUM(pm.PartCalcKg) OVER (
                    PARTITION BY pm.MachineCode, pm.PoolKey
                    ORDER BY pm.Seq ASC
                    ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
                ), 0.00) AS PrevCumCalcKg
            FROM PoolMembers pm
        ),
        FinalPartAlloc AS (
            SELECT
                MachineCode,
                PartNo,
                SUM(CASE WHEN AllocKg > 0 THEN PoolCount ELSE 0 END) AS IssuedCount,
                CAST(ROUND(SUM(AllocKg), 2) AS decimal(12,2)) AS IssuedKg
            FROM (
                SELECT
                    pa.MachineCode,
                    pa.PartNo,
                    pa.PoolCount,
                    CASE
                        WHEN pa.PoolKg <= pa.PrevCumCalcKg THEN CAST(0.00 AS decimal(12,2))
                        WHEN pa.Seq < pa.MemberCount AND pa.PoolKg >= (pa.PrevCumCalcKg + pa.PartCalcKg) THEN pa.PartCalcKg
                        ELSE CAST(pa.PoolKg - pa.PrevCumCalcKg AS decimal(12,2))
                    END AS AllocKg
                FROM PoolAllocated pa
            ) x
            GROUP BY MachineCode, PartNo
        )
        UPDATE mc
        SET
            mc.IssuedTodayCount = fpa.IssuedCount,
            mc.IssuedTodayKg    = fpa.IssuedKg
        FROM #MachineCalc mc
        INNER JOIN FinalPartAlloc fpa
            ON fpa.MachineCode = mc.MachineCode
           AND fpa.PartNo = mc.PartNo;
    END;

    -- Sau khi phân bổ xong các ca dùng chung nhựa trên cùng máy, lọc giữ đúng @FilterPartNo nếu có yêu cầu
    IF @FilterPartNo IS NOT NULL
    BEGIN
        DELETE FROM #MachineCalc WHERE PartNo <> @FilterPartNo;
    END;

    -- =====================================================================================
    -- 9. RESULT SET 1:
    --    - Khi truyền @May = 1 máy (VD: 'C04' hoặc 'C04 650T'): tính & duyệt +-15% cho đúng cặp (Máy, PartNo) đó!
    --    - Khi truyền @May = nhiều máy ('C01,C02'): tách từng dòng theo cặp (Máy, PartNo)!
    --    - Khi @May IS NULL: gộp tổng định mức theo PartNo trên toàn nhà máy (kèm chi tiết từng máy ở Result Set 2).
    -- =====================================================================================
    DECLARE @RequestedCodeLabel nvarchar(100) = CASE
        WHEN @HasMachineFilter = 0 THEN N'ALL'
        WHEN @ValidFilterMachineCount > 0 THEN STUFF((
            SELECT N', ' + x.MachineCode
            FROM (
                SELECT DISTINCT rm.MachineCode
                FROM #RequestedMachines rm
                WHERE rm.IsValid = 1
            ) x
            ORDER BY x.MachineCode ASC
            FOR XML PATH(''), TYPE
        ).value('.', 'nvarchar(max)'), 1, 2, N'')
        ELSE UPPER(@RawMayInput)
    END;

    DECLARE @RequestedNameLabel nvarchar(200) = CASE
        WHEN @HasMachineFilter = 0 THEN N'ALL_MACHINES'
        WHEN @ValidFilterMachineCount > 0 THEN STUFF((
            SELECT N', ' + x.MachineName
            FROM (
                SELECT DISTINCT rm.MachineName
                FROM #RequestedMachines rm
                WHERE rm.IsValid = 1
            ) x
            ORDER BY x.MachineName ASC
            FOR XML PATH(''), TYPE
        ).value('.', 'nvarchar(max)'), 1, 2, N'')
        ELSE @RawMayInput
    END;

    ;WITH GroupedScope AS (
        SELECT
            sc.ScopeMachineCode AS MachineCode,
            CASE WHEN @HasMachineFilter = 1 THEN NULLIF(MAX(ISNULL(mc.MachineName, N'')), N'') ELSE N'ALL_MACHINES' END AS MachineName,
            mc.PartNo,
            NULLIF(MAX(ISNULL(mc.PartName, N'')), N'') AS PartName,
            CASE
                WHEN @HasMachineFilter = 1 THEN NULLIF(MAX(ISNULL(mc.MoldCode, N'')), N'')
                ELSE STUFF((
                    SELECT DISTINCT N', ' + m3.MoldCode
                    FROM #MachineCalc m3
                    WHERE m3.PartNo = mc.PartNo
                    FOR XML PATH('')
                ), 1, 2, N'')
            END AS MoldCode,
            NULLIF(MAX(ISNULL(mc.Grade, N'')), N'') AS Grade,
            NULLIF(MAX(ISNULL(mc.Color, N'')), N'') AS Color,
            NULLIF(MAX(ISNULL(mc.OrderCode, N'')), N'') AS OrderCode,
            NULLIF(MAX(ISNULL(mc.AllApprovedMaterials, N'')), N'') AS AllApprovedMaterials,
            CASE WHEN @HasMachineFilter = 1 THEN NULLIF(MAX(ISNULL(mc.LiveMachineMold, N'')), N'') ELSE NULL END AS LiveMachineMold,
            CASE WHEN @HasMachineFilter = 1 THEN NULLIF(MAX(ISNULL(mc.LiveMachinePartNo, N'')), N'') ELSE NULL END AS LiveMachinePartNo,
            MAX(mc.IsRunningOnMachineNow) AS IsRunningOnMachineNow,
            MIN(mc.FirstStart) AS FirstStart,
            MAX(mc.LastEnd) AS LastEnd,
            STUFF((
                SELECT DISTINCT N'+' + m4.PlanSources
                FROM #MachineCalc m4
                WHERE m4.PartNo = mc.PartNo
                  AND (@HasMachineFilter = 0 OR m4.MachineCode = sc.ScopeMachineCode)
                FOR XML PATH('')
            ), 1, 1, N'') AS PlanSources,
            COUNT(DISTINCT mc.MachineCode) AS MachineCount,
            STUFF((
                SELECT N', ' + m2.MachineCode + N' (' + CAST(CAST(ROUND(m2.ExactRunHours, 2) AS decimal(10,2)) AS nvarchar(20)) + N'h)'
                FROM #MachineCalc m2
                WHERE m2.PartNo = mc.PartNo
                  AND (@HasMachineFilter = 0 OR m2.MachineCode = sc.ScopeMachineCode)
                ORDER BY m2.MachineCode
                FOR XML PATH('')
            ), 1, 2, N'') AS PlannedMachines,
            STUFF((
                SELECT N', ' + fp.MachineCode + N' (' + CAST(fp.MachineHours AS nvarchar(20)) + N'h)'
                FROM #FactoryPartMachines fp
                WHERE fp.PartNo = mc.PartNo
                ORDER BY fp.MachineCode
                FOR XML PATH('')
            ), 1, 2, N'') AS AllFactoryMachinesForPart,
            STUFF((
                SELECT N', ' + lm2.MachineCode
                FROM #LiveMachine lm2
                WHERE lm2.LivePartNo = mc.PartNo
                  AND (@HasMachineFilter = 0 OR lm2.MachineCode = sc.ScopeMachineCode)
                ORDER BY lm2.MachineCode
                FOR XML PATH('')
            ), 1, 2, N'') AS CurrentlyRunningMachines,
            CAST(ROUND(SUM(mc.ExactRunHours), 2) AS decimal(10,2)) AS TotalPlanHours,
            NULLIF(MIN(ISNULL(mc.EffCT, 999999.00)), 999999.00) AS MinCTSec,
            NULLIF(MAX(ISNULL(mc.EffCT, -1.00)), -1.00) AS MaxCTSec,
            STUFF((
                SELECT DISTINCT N', ' + m5.CTSource
                FROM #MachineCalc m5
                WHERE m5.PartNo = mc.PartNo
                  AND (@HasMachineFilter = 0 OR m5.MachineCode = sc.ScopeMachineCode)
                FOR XML PATH('')
            ), 1, 2, N'') AS CTSource,
            NULLIF(MAX(ISNULL(mc.EffCavity, 0)), 0) AS CavityPerShot,
            NULLIF(MAX(ISNULL(mc.EffTotalPartWeightGr, 0)), 0) AS TotalPartWeightGr,
            CAST(ROUND(SUM(mc.PlannedShots), 0) AS int) AS TotalPlannedShots,
            CAST(ROUND(SUM(mc.PlannedPcs), 0) AS int) AS TotalPlannedPcs,
            CAST(ROUND(SUM(mc.CalculatedKg), 2) AS decimal(12,2)) AS CalculatedKg,
            SUM(mc.IssuedTodayCount) AS IssuedTodayCount,
            CAST(ROUND(SUM(mc.IssuedTodayKg), 2) AS decimal(12,2)) AS IssuedTodayKg,
            CAST(0 AS bit) AS IsInvalidMachine,
            CAST(0 AS bit) AS IsWrongMachineForPart,
            CAST(NULL AS nvarchar(300)) AS MachinePlannedPartsToday
        FROM #MachineCalc mc
        CROSS APPLY (
            SELECT ScopeMachineCode = CASE WHEN @HasMachineFilter = 1 THEN mc.MachineCode ELSE N'ALL' END
        ) sc
        GROUP BY
            sc.ScopeMachineCode,
            mc.PartNo
    ),
    DiagnosticEmpty AS (
        -- Trả về dòng chẩn đoán rõ ràng khi không tìm thấy lịch chạy thỏa mãn cặp (@May, @PartNo)
        SELECT
            @RequestedCodeLabel AS MachineCode,
            @RequestedNameLabel AS MachineName,
            @FilterPartNo AS PartNo,
            CAST(NULL AS nvarchar(100)) AS PartName,
            CAST(NULL AS nvarchar(200)) AS MoldCode,
            mm.Grade,
            mm.Color,
            mm.OrderCode,
            mm.AllApprovedMaterials,
            lm1.LiveMoldRaw AS LiveMachineMold,
            lm1.LivePartNo AS LiveMachinePartNo,
            CASE WHEN @FilterPartNo IS NOT NULL AND lm1.LivePartNo = @FilterPartNo THEN 1 ELSE 0 END AS IsRunningOnMachineNow,
            CAST(NULL AS datetime) AS FirstStart,
            CAST(NULL AS datetime) AS LastEnd,
            CAST(NULL AS nvarchar(100)) AS PlanSources,
            0 AS MachineCount,
            CAST(NULL AS nvarchar(200)) AS PlannedMachines,
            CASE WHEN @FilterPartNo IS NOT NULL THEN STUFF((
                SELECT N', ' + fp.MachineCode + N' (' + CAST(fp.MachineHours AS nvarchar(20)) + N'h)'
                FROM #FactoryPartMachines fp
                WHERE fp.PartNo = @FilterPartNo
                ORDER BY fp.MachineCode
                FOR XML PATH('')
            ), 1, 2, N'') ELSE NULL END AS AllFactoryMachinesForPart,
            CAST(NULL AS nvarchar(100)) AS CurrentlyRunningMachines,
            CAST(0.00 AS decimal(10,2)) AS TotalPlanHours,
            CAST(NULL AS decimal(10,2)) AS MinCTSec,
            CAST(NULL AS decimal(10,2)) AS MaxCTSec,
            CAST(NULL AS nvarchar(100)) AS CTSource,
            mm.CavityPerShot,
            mm.TotalPartWeightGr,
            0 AS TotalPlannedShots,
            0 AS TotalPlannedPcs,
            CAST(0.00 AS decimal(12,2)) AS CalculatedKg,
            ISNULL(unplanHis.IssuedCount, 0) AS IssuedTodayCount,
            ISNULL(unplanHis.IssuedKg, CAST(0.00 AS decimal(12,2))) AS IssuedTodayKg,
            CAST(CASE WHEN @HasMachineFilter = 1 AND @ValidFilterMachineCount = 0 THEN 1 ELSE 0 END AS bit) AS IsInvalidMachine,
            CAST(CASE
                WHEN @HasMachineFilter = 1 AND @ValidFilterMachineCount > 0 AND @FilterPartNo IS NOT NULL
                     AND EXISTS (SELECT 1 FROM #FactoryPartMachines fp WHERE fp.PartNo = @FilterPartNo)
                    THEN 1
                ELSE 0
            END AS bit) AS IsWrongMachineForPart,
            CASE WHEN @HasMachineFilter = 1 AND @ValidFilterMachineCount > 0 THEN STUFF((
                SELECT N', ' + fp2.MachineCode + N':' + fp2.PartNo + N' (' + CAST(fp2.MachineHours AS nvarchar(20)) + N'h)'
                FROM #FactoryPartMachines fp2
                INNER JOIN (SELECT DISTINCT MachineCode FROM #RequestedMachines WHERE IsValid = 1) rm2 ON rm2.MachineCode = fp2.MachineCode
                ORDER BY fp2.MachineCode, fp2.PartNo
                FOR XML PATH('')
            ), 1, 2, N'') ELSE NULL END AS MachinePlannedPartsToday
        FROM (SELECT 1 AS dummy) d
        LEFT JOIN #MatMaster mm ON mm.PartNo = @FilterPartNo
        OUTER APPLY (
            SELECT TOP 1 lm.LiveMoldRaw, lm.LivePartNo
            FROM #LiveMachine lm
            ORDER BY lm.MachineCode
        ) lm1
        OUTER APPLY (
            SELECT
                COUNT(*) AS IssuedCount,
                CAST(ROUND(ISNULL(SUM(th.QtyKg), 0.00), 2) AS decimal(12,2)) AS IssuedKg
            FROM #TankHistoryToday th
            WHERE @FilterPartNo IS NOT NULL
              AND (@HasMachineFilter = 0 OR EXISTS (SELECT 1 FROM #RequestedMachines rm WHERE rm.IsValid = 1 AND rm.MachineCode = th.MachineCode))
              AND EXISTS (
                  SELECT 1
                  FROM #PartApprovedResins par
                  WHERE par.PartNo = @FilterPartNo
                    AND (
                        (th.OrderCode IS NOT NULL AND par.OrderCode = th.OrderCode)
                        OR (
                            th.OrderCode IS NULL
                            AND th.NormGrade <> N''
                            AND par.NormGrade = th.NormGrade
                            AND (par.NormColor = th.NormColor OR (th.NormColor <> N'' AND CHARINDEX(th.NormColor, par.NormColor) > 0))
                        )
                    )
              )
        ) unplanHis
        WHERE (@FilterPartNo IS NOT NULL OR @HasMachineFilter = 1)
          AND NOT EXISTS (SELECT 1 FROM #MachineCalc)
    ),
    FinalSummary AS (
        SELECT
            @Ngay AS PlanDate,
            @DayStart AS WindowStart,
            @DayEnd AS WindowEnd,
            u.MachineCode,
            u.MachineName,
            u.PartNo,
            u.PartName,
            u.MoldCode,
            u.Grade,
            u.Color,
            u.OrderCode,
            u.AllApprovedMaterials,
            u.LiveMachineMold,
            u.LiveMachinePartNo,
            u.IsRunningOnMachineNow,
            u.FirstStart,
            u.LastEnd,
            u.PlanSources,
            u.MachineCount,
            u.PlannedMachines,
            u.AllFactoryMachinesForPart,
            u.MachinePlannedPartsToday,
            u.CurrentlyRunningMachines,
            u.TotalPlanHours,
            u.MinCTSec,
            u.MaxCTSec,
            u.CTSource,
            u.CavityPerShot,
            u.TotalPartWeightGr,
            u.TotalPlannedShots,
            u.TotalPlannedPcs,
            u.CalculatedKg,
            @TolerancePct AS TolerancePct,
            bnd.MinAllowedKg,
            bnd.MaxAllowedKg,
            CAST(CEILING(u.CalculatedKg / 25.0) AS int) AS StandardBags25Kg,
            CAST(FLOOR(bnd.MaxAllowedKg / 25.0) AS int) AS MaxFullBags25Kg,
            ISNULL(ps.StockAvailableKg, CAST(0.00 AS decimal(12,2))) AS StockAvailableKg,
            ISNULL(ps.StockPalletCount, 0) AS StockPalletCount,
            ps.NextFifoPallet,
            u.IssuedTodayCount,
            u.IssuedTodayKg,
            CAST(CASE WHEN u.CalculatedKg > u.IssuedTodayKg THEN u.CalculatedKg - u.IssuedTodayKg ELSE 0.00 END AS decimal(12,2)) AS RemainingCalcKg,
            CAST(CASE WHEN bnd.MaxAllowedKg > u.IssuedTodayKg THEN bnd.MaxAllowedKg - u.IssuedTodayKg ELSE 0.00 END AS decimal(12,2)) AS RemainingMaxAllowedKg,
            CAST(FLOOR((CASE WHEN bnd.MaxAllowedKg > u.IssuedTodayKg THEN bnd.MaxAllowedKg - u.IssuedTodayKg ELSE 0.00 END) / 25.0) AS int) AS RemainingMaxBags25Kg,
            CASE
                WHEN @HasMaterialIdentity = 1 AND u.PartNo IS NOT NULL
                     AND EXISTS (
                         SELECT 1
                         FROM #PartApprovedResins par
                         WHERE par.PartNo = u.PartNo
                           AND (
                               (@CheckedPalletOrderCode IS NOT NULL AND par.OrderCode = @CheckedPalletOrderCode)
                               OR (
                                   @CheckedPalletOrderCode IS NULL
                                   AND @CheckedPalletNormGrade <> N''
                                   AND par.NormGrade = @CheckedPalletNormGrade
                                   AND (par.NormColor = @CheckedPalletNormColor OR (@CheckedPalletNormColor <> N'' AND CHARINDEX(@CheckedPalletNormColor, par.NormColor) > 0))
                               )
                           )
                     )
                    THEN CAST(1 AS bit)
                ELSE CAST(0 AS bit)
            END AS IsPalletMaterialMatch,
            u.IsInvalidMachine,
            u.IsWrongMachineForPart
        FROM (
            SELECT * FROM GroupedScope
            UNION ALL
            SELECT * FROM DiagnosticEmpty
        ) u
        LEFT JOIN #PartStockSummary ps ON ps.PartNo = u.PartNo
        CROSS APPLY (
            SELECT
                MinAllowedKg = CAST(ROUND(u.CalculatedKg * (1.0 - @TolerancePct / 100.0), 2) AS decimal(12,2)),
                MaxAllowedKg = CAST(ROUND(u.CalculatedKg * (1.0 + @TolerancePct / 100.0), 2) AS decimal(12,2))
        ) bnd
    )
    SELECT
        fs.PlanDate,
        fs.WindowStart,
        fs.WindowEnd,
        fs.MachineCode,
        fs.MachineName,
        fs.PartNo,
        fs.PartName,
        fs.MoldCode,
        fs.Grade,
        fs.Color,
        fs.OrderCode,
        fs.AllApprovedMaterials,
        fs.LiveMachineMold,
        fs.LiveMachinePartNo,
        fs.IsRunningOnMachineNow,
        fs.FirstStart,
        fs.LastEnd,
        fs.PlanSources,
        fs.MachineCount,
        fs.PlannedMachines,
        fs.AllFactoryMachinesForPart,
        fs.MachinePlannedPartsToday,
        fs.CurrentlyRunningMachines,
        fs.TotalPlanHours,
        fs.MinCTSec,
        fs.MaxCTSec,
        fs.CTSource,
        fs.CavityPerShot,
        fs.TotalPartWeightGr,
        fs.TotalPlannedShots,
        fs.TotalPlannedPcs,
        fs.CalculatedKg,
        fs.TolerancePct,
        fs.MinAllowedKg,
        fs.MaxAllowedKg,
        fs.StandardBags25Kg,
        fs.MaxFullBags25Kg,
        fs.StockAvailableKg,
        fs.StockPalletCount,
        fs.NextFifoPallet,
        fs.IssuedTodayCount,
        fs.IssuedTodayKg,
        fs.RemainingCalcKg,
        fs.RemainingMaxAllowedKg,
        fs.RemainingMaxBags25Kg,
        @CheckedPalletId AS CheckedPalletId,
        @CheckedPalletOrderCode AS CheckedPalletOrderCode,
        @CheckedPalletStockKg AS CheckedPalletStockKg,
        @CheckedPalletLocation AS CheckedPalletLocation,
        @PalletFifoCheck AS PalletFifoCheck,
        @CheckedTankId AS CheckedTankId,
        @CheckedTankPalletId AS CheckedTankPalletId,
        @CheckedTankDryId AS CheckedTankDryId,
        @CheckedTankTotalKg AS CheckedTankTotalKg,
        @EffectiveRequestKg AS RequestIssueKg,
        CASE
            WHEN @EffectiveRequestKg IS NULL THEN CAST(NULL AS decimal(12,2))
            ELSE CAST(ROUND(fs.IssuedTodayKg + @EffectiveRequestKg, 2) AS decimal(12,2))
        END AS ProjectedCumulativeKg,
        CASE
            WHEN @EffectiveRequestKg IS NULL THEN CAST(NULL AS decimal(10,2))
            WHEN fs.CalculatedKg <= 0 THEN CAST(NULL AS decimal(10,2))
            ELSE CAST(ROUND((((fs.IssuedTodayKg + @EffectiveRequestKg) - fs.CalculatedKg) / fs.CalculatedKg) * 100.0, 2) AS decimal(10,2))
        END AS DiffFromCalcPct,
        CASE
            WHEN fs.IsInvalidMachine = 1 THEN N'INVALID_MACHINE'
            WHEN fs.IsWrongMachineForPart = 1 THEN N'WRONG_MACHINE_FOR_PART'
            WHEN fs.MachineCount = 0 AND @HasMachineFilter = 1 AND @FilterPartNo IS NULL THEN N'MACHINE_IDLE_TODAY'
            WHEN fs.MachineCount = 0 THEN N'NOT_IN_TODAY_PLAN'
            WHEN fs.CalculatedKg <= 0 THEN N'MISSING_MASTER_OR_CT'
            WHEN @HasTankFilter = 1 AND @TankExists = 0 THEN N'TANK_NOT_FOUND'
            WHEN @HasPalletFilter = 1 AND @PalletExists = 0 THEN N'PALLET_NOT_FOUND'
            WHEN @IsTankPalletMismatch = 1 THEN N'TANK_PALLET_MISMATCH'
            WHEN @HasMaterialIdentity = 1 AND fs.IsPalletMaterialMatch = 0 THEN N'WRONG_MATERIAL_FOR_PART'
            WHEN @IsWeightFromTank = 1 AND ISNULL(@CheckedTankTotalKg, 0) <= 0 THEN N'EMPTY_TANK'
            WHEN @HasPalletFilter = 1 AND @IsWeightFromTank = 0 AND @EffectiveRequestKg IS NULL AND ISNULL(@CheckedPalletStockKg, 0) <= 0 THEN N'EMPTY_PALLET_STOCK'
            WHEN @HasPalletFilter = 1 AND @IsWeightFromTank = 0 AND @EffectiveRequestKg IS NOT NULL AND @EffectiveRequestKg > 0 AND ISNULL(@CheckedPalletStockKg, 0) < @EffectiveRequestKg THEN N'INSUFFICIENT_PALLET_STOCK'
            WHEN @EffectiveRequestKg IS NULL AND fs.IssuedTodayKg <= 0 THEN N'QUOTA_READY'
            WHEN @EffectiveRequestKg IS NULL AND fs.IssuedTodayKg > fs.MaxAllowedKg THEN N'ALREADY_OVER_LIMIT (+' + CAST(@TolerancePct AS nvarchar(10)) + N'%)'
            WHEN @EffectiveRequestKg IS NULL AND fs.IssuedTodayKg < fs.MinAllowedKg THEN N'QUOTA_PARTIAL_ISSUED'
            WHEN @EffectiveRequestKg IS NULL THEN N'QUOTA_WITHIN_LIMIT'
            WHEN @EffectiveRequestKg <= 0 THEN N'INVALID_REQUEST_QTY'
            WHEN (fs.IssuedTodayKg + @EffectiveRequestKg) > fs.MaxAllowedKg THEN N'OVER_LIMIT (+' + CAST(@TolerancePct AS nvarchar(10)) + N'%)'
            WHEN (fs.IssuedTodayKg + @EffectiveRequestKg) < fs.MinAllowedKg THEN N'APPROVED_BELOW_MIN (-' + CAST(@TolerancePct AS nvarchar(10)) + N'%)'
            ELSE N'APPROVED_WITHIN_LIMIT'
        END AS IssueCheckResult,
        CASE
            WHEN @EffectiveRequestKg IS NULL AND @HasPalletFilter = 0 AND @HasTankFilter = 0 THEN CAST(NULL AS bit)
            WHEN fs.IsInvalidMachine = 1 OR fs.IsWrongMachineForPart = 1 OR fs.MachineCount = 0 OR fs.CalculatedKg <= 0 THEN CAST(0 AS bit)
            WHEN @HasTankFilter = 1 AND (@TankExists = 0 OR @IsTankPalletMismatch = 1) THEN CAST(0 AS bit)
            WHEN @HasPalletFilter = 1 AND @PalletExists = 0 THEN CAST(0 AS bit)
            WHEN @HasMaterialIdentity = 1 AND fs.IsPalletMaterialMatch = 0 THEN CAST(0 AS bit)
            WHEN @IsWeightFromTank = 1 AND ISNULL(@CheckedTankTotalKg, 0) <= 0 THEN CAST(0 AS bit)
            WHEN @HasPalletFilter = 1 AND @IsWeightFromTank = 0 AND (
                ISNULL(@CheckedPalletStockKg, 0) <= 0
                OR (@EffectiveRequestKg IS NOT NULL AND ISNULL(@CheckedPalletStockKg, 0) < @EffectiveRequestKg)
            ) THEN CAST(0 AS bit)
            WHEN @EffectiveRequestKg IS NULL THEN CASE WHEN fs.IssuedTodayKg < fs.MaxAllowedKg THEN CAST(1 AS bit) ELSE CAST(0 AS bit) END
            WHEN @EffectiveRequestKg <= 0 THEN CAST(0 AS bit)
            WHEN (fs.IssuedTodayKg + @EffectiveRequestKg) <= fs.MaxAllowedKg THEN CAST(1 AS bit)
            ELSE CAST(0 AS bit)
        END AS IsAllowedToIssue,
        fs.IsInvalidMachine,
        fs.IsPalletMaterialMatch
    INTO #FinalOutput
    FROM FinalSummary fs;

    -- Cầu nối nội bộ khi được gọi từ Mate_OutputTank (không dùng INSERT...EXEC lồng nhau, không rò rỉ Result Set)
    IF OBJECT_ID('tempdb..#MateQuotaInternalBridge') IS NOT NULL
    BEGIN
        INSERT INTO #MateQuotaInternalBridge (
            MachineCode, MachineName, PartNo, Grade, Color, OrderCode, AllApprovedMaterials,
            CalculatedKg, MinAllowedKg, MaxAllowedKg, IssuedTodayKg, RemainingMaxAllowedKg,
            IsInvalidMachine, MachineCount, IssueCheckResult
        )
        SELECT
            fo.MachineCode, fo.MachineName, fo.PartNo, fo.Grade, fo.Color, fo.OrderCode, fo.AllApprovedMaterials,
            fo.CalculatedKg, fo.MinAllowedKg, fo.MaxAllowedKg, fo.IssuedTodayKg, fo.RemainingMaxAllowedKg,
            fo.IsInvalidMachine, fo.MachineCount, fo.IssueCheckResult
        FROM #FinalOutput fo
        ORDER BY fo.CalculatedKg DESC, fo.MachineCode ASC, fo.PartNo ASC;

        RETURN;
    END;

    -- Hook cho proc cha (Mate_Check_Mch_Supply_Material / _Nhua_Cu) lấy trực tiếp kết quả không bị lỗi nested INSERT EXEC
    IF OBJECT_ID('tempdb..#MateQuotaCallerResult') IS NOT NULL
    BEGIN
        INSERT INTO #MateQuotaCallerResult (
            PlanDate, MachineCode, PartNo, MoldCode, Grade, Color, OrderCode,
            AllApprovedMaterials, IsRunningOnMachineNow, FirstStart, LastEnd,
            TotalPlannedPcs, CalculatedKg, MaxAllowedKg, IssuedTodayKg
        )
        SELECT
            fo.PlanDate, fo.MachineCode, fo.PartNo, fo.MoldCode, fo.Grade, fo.Color, fo.OrderCode,
            fo.AllApprovedMaterials, fo.IsRunningOnMachineNow, fo.FirstStart, fo.LastEnd,
            fo.TotalPlannedPcs, fo.CalculatedKg, fo.MaxAllowedKg, fo.IssuedTodayKg
        FROM #FinalOutput fo;
        RETURN;
    END;

    SELECT
        fo.PlanDate,
        fo.WindowStart,
        fo.WindowEnd,
        fo.MachineCode,
        fo.MachineName,
        fo.PartNo,
        fo.PartName,
        fo.MoldCode,
        fo.Grade,
        fo.Color,
        fo.OrderCode,
        fo.AllApprovedMaterials,
        fo.LiveMachineMold,
        fo.LiveMachinePartNo,
        fo.IsRunningOnMachineNow,
        fo.FirstStart,
        fo.LastEnd,
        fo.PlanSources,
        fo.MachineCount,
        fo.PlannedMachines,
        fo.AllFactoryMachinesForPart,
        fo.MachinePlannedPartsToday,
        fo.CurrentlyRunningMachines,
        fo.TotalPlanHours,
        fo.MinCTSec,
        fo.MaxCTSec,
        fo.CTSource,
        fo.CavityPerShot,
        fo.TotalPartWeightGr,
        fo.TotalPlannedShots,
        fo.TotalPlannedPcs,
        fo.CalculatedKg,
        fo.TolerancePct,
        fo.MinAllowedKg,
        fo.MaxAllowedKg,
        fo.StandardBags25Kg,
        fo.MaxFullBags25Kg,
        fo.StockAvailableKg,
        fo.StockPalletCount,
        fo.NextFifoPallet,
        fo.IssuedTodayCount,
        fo.IssuedTodayKg,
        fo.RemainingCalcKg,
        fo.RemainingMaxAllowedKg,
        fo.RemainingMaxBags25Kg,
        fo.CheckedPalletId,
        fo.CheckedPalletOrderCode,
        fo.CheckedPalletStockKg,
        fo.CheckedPalletLocation,
        fo.PalletFifoCheck,
        fo.CheckedTankId,
        fo.CheckedTankPalletId,
        fo.CheckedTankDryId,
        fo.CheckedTankTotalKg,
        fo.RequestIssueKg,
        fo.ProjectedCumulativeKg,
        fo.DiffFromCalcPct,
        fo.IssueCheckResult,
        fo.IsAllowedToIssue
    FROM #FinalOutput fo
    ORDER BY fo.CalculatedKg DESC, fo.MachineCode ASC, fo.PartNo ASC;

    -- =====================================================================================
    -- 10. RESULT SET 2 (Chỉ hiển thị khi user chủ động truyền @IncludeDetail = 1):
    --     - Nếu @May IS NULL: hiện chi tiết từng Máy chạy PartNo đó.
    --     - Nếu đã truyền @May (Bảng 1 đã ở cấp từng Máy): hiện chi tiết từng Khung giờ (Timeline Segments) để không bị lặp bảng!
    -- =====================================================================================
    IF @IncludeDetail = 1
    BEGIN
        IF @HasMachineFilter = 0
        BEGIN
            SELECT
                @Ngay AS PlanDate,
                mc.MachineCode,
                mc.MachineName,
                mc.MachineVendor,
                mc.PartNo,
                mc.PartName,
                mc.MoldCode,
                mc.DieNo,
                mc.FirstStart,
                mc.LastEnd,
                mc.RunHours,
                mc.PlanSources,
                mc.LiveMachineMold,
                mc.LiveMachinePartNo,
                mc.IsRunningOnMachineNow,
                mc.Grade,
                mc.Color,
                mc.OrderCode,
                mc.EffCT AS CycleTimeSec,
                mc.CTSource,
                mc.EffCavity AS CavityPerShot,
                mc.EffTotalPartWeightGr AS TotalPartWeightGr,
                mc.ShotWeightGr,
                CAST(ROUND(mc.PlannedShots, 0) AS int) AS PlannedShots,
                CAST(ROUND(mc.PlannedPcs, 0) AS int) AS PlannedPcs,
                CAST(ROUND(mc.CalculatedKg, 2) AS decimal(12,2)) AS MachineCalculatedKg,
                CAST(ROUND(mc.CalculatedKg * (1.0 - @TolerancePct / 100.0), 2) AS decimal(12,2)) AS MachineMinKg,
                CAST(ROUND(mc.CalculatedKg * (1.0 + @TolerancePct / 100.0), 2) AS decimal(12,2)) AS MachineMaxKg,
                mc.IssuedTodayCount AS MachineIssuedCount,
                mc.IssuedTodayKg AS MachineIssuedKg,
                CAST(CASE
                    WHEN ROUND(mc.CalculatedKg * (1.0 + @TolerancePct / 100.0), 2) > mc.IssuedTodayKg
                        THEN ROUND(mc.CalculatedKg * (1.0 + @TolerancePct / 100.0), 2) - mc.IssuedTodayKg
                    ELSE 0.00
                END AS decimal(12,2)) AS MachineRemainingMaxKg
            FROM #MachineCalc mc
            ORDER BY mc.PartNo ASC, mc.MachineCode ASC;
        END
        ELSE
        BEGIN
            SELECT
                @Ngay AS PlanDate,
                ts.MachineCode,
                ISNULL(cat.MachineName, ts.MachineCode) AS MachineName,
                ts.PartNo,
                ts.RawMold AS MoldCode,
                ts.DieNo,
                ts.SegStart AS SegmentStart,
                ts.SegEnd AS SegmentEnd,
                CAST(ROUND(DATEDIFF(SECOND, ts.SegStart, ts.SegEnd) / 3600.0, 2) AS decimal(10,2)) AS SegmentHours,
                ts.TimelineSource
            FROM #TimelineSegments ts
            LEFT JOIN #MachineCatalog cat ON cat.MachineCode = ts.MachineCode
            WHERE (@FilterPartNo IS NULL OR ts.PartNo = @FilterPartNo)
              AND EXISTS (SELECT 1 FROM #RequestedMachines rm WHERE rm.IsValid = 1 AND rm.MachineCode = ts.MachineCode)
            ORDER BY ts.MachineCode ASC, ts.SegStart ASC;
        END;
    END;
END;

GO

