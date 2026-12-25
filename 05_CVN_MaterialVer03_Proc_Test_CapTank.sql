USE [MaterialVer03];
GO
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO

/* ============================================================================
   Procedure : dbo.Mate_Get_Test_CapTank
   Mô tả     : Lấy nhanh danh sách (Tên máy, ID Pallet FIFO #1, LotNo vỏ bao,
               Tank trống) sẵn sàng test màn hình capTank.php (Nhựa mới).
   Cách gọi  :
       EXEC dbo.Mate_Get_Test_CapTank;                      -- Top 30 cặp tất cả máy
       EXEC dbo.Mate_Get_Test_CapTank @May = N'A01';        -- Lọc theo 1 máy
       EXEC dbo.Mate_Get_Test_CapTank @Ngay = '2026-12-25'; -- Chỉ định ngày kế hoạch
   ============================================================================ */
CREATE OR ALTER PROCEDURE [dbo].[Mate_Get_Test_CapTank]
    @May  NVARCHAR(50) = NULL,
    @Ngay DATE         = NULL,
    @Top  INT          = 30
AS
BEGIN
    SET NOCOUNT ON;

    IF @Top IS NULL OR @Top <= 0 SET @Top = 30;

    -- Chuẩn hóa bộ lọc @May (nếu có truyền, VD: 'A1', 'MAY_A01', 'A01 350T' -> 'A01')
    DECLARE @mcClean NVARCHAR(50) = NULLIF(UPPER(LTRIM(RTRIM(ISNULL(@May, N'')))), N'');
    IF @mcClean IS NOT NULL
    BEGIN
        IF @mcClean LIKE N'MAY[_-]%' SET @mcClean = SUBSTRING(@mcClean, 5, 50);
        ELSE IF @mcClean LIKE N'MCH[_-]%' SET @mcClean = SUBSTRING(@mcClean, 5, 50);
        IF CHARINDEX(N' ', @mcClean) > 1 SET @mcClean = LEFT(@mcClean, CHARINDEX(N' ', @mcClean) - 1);
        IF LEN(@mcClean) = 2 AND SUBSTRING(@mcClean, 2, 1) LIKE N'[0-9]'
            SET @mcClean = LEFT(@mcClean, 1) + N'0' + RIGHT(@mcClean, 1);
    END;

    -- 1) Xác định ngày kế hoạch (y hệt logic Mate_Check_Mch_Supply_Material)
    DECLARE @now DATETIME = GETDATE();
    DECLARE @effDate DATE = ISNULL(@Ngay,
        CASE WHEN CAST(@now AS TIME) < '08:00:00'
             THEN DATEADD(DAY, -1, CAST(@now AS DATE))
             ELSE CAST(@now AS DATE)
        END);

    IF @Ngay IS NULL
    BEGIN
        DECLARE @maxPlanDate DATE;
        SELECT @maxPlanDate = MAX(d) FROM (
            SELECT MAX(ngay) AS d FROM [QUALITY_CONTROL_SYS_3_0].[dbo].[PLAN_DailyProduction] WITH (NOLOCK)
            UNION ALL
            SELECT MAX(ngay) AS d FROM [QUALITY_CONTROL_SYS_3_0].[dbo].[PLAN_Dandory] WITH (NOLOCK)
        ) x;
        IF @maxPlanDate IS NOT NULL AND @maxPlanDate < DATEADD(DAY, -7, CAST(@now AS DATE))
            SET @effDate = @maxPlanDate;
    END;

    -- 2) Result Set 1: Danh sách (Máy + ID Pallet FIFO #1 + LotNo vỏ bao)
    ;WITH PlanMc AS (
        SELECT DISTINCT
            CASE WHEN LEN(mc) = 2 AND SUBSTRING(mc, 2, 1) LIKE '[0-9]'
                 THEN LEFT(mc, 1) + '0' + RIGHT(mc, 1) ELSE mc END AS May,
            LEFT(REPLACE(REPLACE(UPPER(LTRIM(RTRIM(masp))), '_', '-'), '.', '-'), 8) AS PartNo
        FROM (
            SELECT UPPER(LTRIM(RTRIM(Machine))) AS mc, Masp AS masp
            FROM [QUALITY_CONTROL_SYS_3_0].[dbo].[PLAN_DailyProduction] WITH (NOLOCK)
            WHERE ngay = @effDate
              AND NULLIF(LTRIM(RTRIM(Masp)), '') IS NOT NULL
              AND UPPER(LTRIM(RTRIM(Masp))) NOT IN ('0','O','NULL')
            UNION
            SELECT UPPER(LTRIM(RTRIM(may))) AS mc, khuonlap AS masp
            FROM [QUALITY_CONTROL_SYS_3_0].[dbo].[PLAN_Dandory] WITH (NOLOCK)
            WHERE ngay = @effDate AND ISNULL(status, 0) <> 1
              AND NULLIF(LTRIM(RTRIM(khuonlap)), '') IS NOT NULL
              AND UPPER(LTRIM(RTRIM(khuonlap))) NOT IN ('0','O','NULL')
        ) u
        WHERE mc <> ''
    ),
    FifoPallet AS (
        SELECT
            s.ID AS ID_Pallet,
            s.Qty AS Qty_Ton,
            s.ID_Location AS Vi_Tri,
            s.Fifo,
            UPPER(LTRIM(RTRIM(si.ID_Master_Material))) AS OrderCode,
            UPPER(LTRIM(RTRIM(si.Grade))) AS Grade,
            UPPER(LTRIM(RTRIM(si.Color_Code))) AS Color_Code,
            LTRIM(RTRIM(si.Lot_No)) AS Lot_No,
            RANK() OVER (
                PARTITION BY UPPER(LTRIM(RTRIM(si.ID_Master_Material)))
                ORDER BY s.Fifo ASC
            ) AS rnk
        FROM dbo.Mate_Stock s WITH (NOLOCK)
        JOIN dbo.Mate_Store_In_New si WITH (NOLOCK) ON si.ID = s.ID
        WHERE s.Qty > 0
          AND NULLIF(LTRIM(RTRIM(ISNULL(s.ID_Location, ''))), '') IS NOT NULL
          AND UPPER(LTRIM(RTRIM(s.ID_Location))) <> 'OVER'
          AND NULLIF(LTRIM(RTRIM(ISNULL(si.ID_Master_Material, ''))), '') IS NOT NULL
    )
    SELECT DISTINCT TOP (@Top)
        @effDate       AS Ngay_Plan,
        p.May          AS Ten_May,
        fp.ID_Pallet,
        fp.Lot_No      AS LotNo_VoBao,
        fp.Qty_Ton,
        fp.Vi_Tri,
        fp.Fifo,
        fp.OrderCode,
        fp.Grade,
        fp.Color_Code,
        p.PartNo
    FROM PlanMc p
    JOIN dbo.material_master mm WITH (NOLOCK)
        ON UPPER(LTRIM(RTRIM(mm.part_no))) = p.PartNo
    JOIN FifoPallet fp
        ON fp.rnk = 1
       AND (
            fp.OrderCode = UPPER(LTRIM(RTRIM(ISNULL(mm.order_code, ''))))
            OR (fp.Grade = UPPER(LTRIM(RTRIM(ISNULL(mm.grade, ''))))
                AND fp.Color_Code = UPPER(LTRIM(RTRIM(ISNULL(mm.color, '')))))
       )
    WHERE @mcClean IS NULL OR p.May = @mcClean
    ORDER BY p.May, fp.Fifo;

    -- 3) Result Set 2: Danh sách Tank trống sẵn sàng test
    SELECT TOP 15
        Tank,
        Qty,
        Loca,
        Stat
    FROM dbo.Mate_Info_Tank WITH (NOLOCK)
    WHERE ISNULL(Qty, 0) = 0
      AND NULLIF(LTRIM(RTRIM(ISNULL(ID, ''))), '') IS NULL
    ORDER BY Tank;
END;
GO
