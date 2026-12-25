/* ============================================================================
   MIGRATION: Store In Ver 02 (Web PDA + Cổng cân InGate + Nhựa nghiền Regrind)
   Áp dụng cho: DB Material (Prod 10.16.1.61) hoặc MaterialProd (Local test)
   Nguyên tắc an toàn:
     - Idempotent (chạy lại nhiều lần không lỗi)
     - KHÔNG đổi kiểu dữ liệu Mate_His_Input_Tank.ID_In (giữ varchar(100))
     - KHÔNG xóa bảng/cột/proc đang chạy của CTS Prod
     - Dữ liệu lịch sử Mate_Store_In_New được đánh dấu isStoreIn = 1
     - Toàn bộ proc dùng dbo.* (không hardcode [Material]) để chạy đúng mọi DB
   ============================================================================ */

SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO

/* ============================================================================
   PHẦN 1: ALTER CÁC BẢNG HIỆN CÓ (THÊM CỘT MỚI CHO LUỒNG STORE IN)
   ============================================================================ */

-- 1.1. Mate_Store_In_New: thêm isStoreIn, QtyActual, type_Bi
IF COL_LENGTH('dbo.Mate_Store_In_New', 'isStoreIn') IS NULL
BEGIN
    ALTER TABLE dbo.Mate_Store_In_New
        ADD isStoreIn bit NULL CONSTRAINT DF_Mate_Store_In_New_isStoreIn DEFAULT ((0));
END
GO

-- Đánh dấu toàn bộ bản ghi lịch sử cũ là đã nhập kho (isStoreIn = 1)
-- để InGate chỉ hiển thị các pallet mới chờ cân (isStoreIn = 0)
UPDATE dbo.Mate_Store_In_New
SET isStoreIn = 1
WHERE isStoreIn IS NULL;
GO

IF COL_LENGTH('dbo.Mate_Store_In_New', 'QtyActual') IS NULL
    ALTER TABLE dbo.Mate_Store_In_New ADD QtyActual float NULL;
GO

IF COL_LENGTH('dbo.Mate_Store_In_New', 'type_Bi') IS NULL
    ALTER TABLE dbo.Mate_Store_In_New ADD type_Bi nvarchar(50) NULL;
GO

-- 1.2. Mate_Master_Inform: thêm Typee (hỗ trợ khu FA), TypeMate, ID_Type_Pallet
IF COL_LENGTH('dbo.Mate_Master_Inform', 'Typee') IS NULL
    ALTER TABLE dbo.Mate_Master_Inform ADD Typee varchar(100) NULL;
GO

IF COL_LENGTH('dbo.Mate_Master_Inform', 'TypeMate') IS NULL
    ALTER TABLE dbo.Mate_Master_Inform ADD TypeMate varchar(100) NULL;
GO

IF COL_LENGTH('dbo.Mate_Master_Inform', 'ID_Type_Pallet') IS NULL
    ALTER TABLE dbo.Mate_Master_Inform ADD ID_Type_Pallet varchar(10) NULL;
GO

-- 1.3. Mate_Receiving_Data: thêm DIM
IF COL_LENGTH('dbo.Mate_Receiving_Data', 'DIM') IS NULL
    ALTER TABLE dbo.Mate_Receiving_Data ADD DIM nvarchar(100) NULL;
GO

-- 1.4. Mate_Info_Tank: thêm totalQty, Loca (phục vụ Gate / OutGate)
IF COL_LENGTH('dbo.Mate_Info_Tank', 'totalQty') IS NULL
    ALTER TABLE dbo.Mate_Info_Tank ADD totalQty float NULL;
GO

IF COL_LENGTH('dbo.Mate_Info_Tank', 'Loca') IS NULL
    ALTER TABLE dbo.Mate_Info_Tank ADD Loca varchar(50) NULL;
GO

/* ============================================================================
   PHẦN 2: TẠO MỚI CÁC BẢNG PHỤC VỤ STORE IN / INGATE / REGRIND
   ============================================================================ */

-- 2.1. Danh mục bì pallet (trừ bì tại cổng cân InGate)
IF OBJECT_ID('dbo.Mate_Master_Pallet', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.Mate_Master_Pallet(
        ID int IDENTITY(1,1) NOT NULL,
        Type_Pallet nvarchar(50) NULL,
        Weightt float NULL,
        CONSTRAINT PK_Mate_Master_Pallet PRIMARY KEY CLUSTERED (ID ASC)
    );
END
GO

-- 2.2. Đăng ký nhập kho nhựa nghiền (cân từng bao tại RegrindStore)
IF OBJECT_ID('dbo.Mate_Reg_Store_In', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.Mate_Reg_Store_In(
        ID varchar(30) NOT NULL,
        KmCode varchar(30) NULL,
        Dim varchar(30) NULL,
        Grade varchar(30) NULL,
        Color varchar(30) NULL,
        Qty float NULL,
        Mc varchar(30) NULL,
        Code varchar(30) NULL,
        Name nvarchar(200) NULL,
        LotIn varchar(30) NULL,
        sTime datetime NULL CONSTRAINT DF_Mate_Reg_Store_In_sTime DEFAULT (getdate()),
        locKimLoai varchar(30) NULL,
        CONSTRAINT PK_Mate_Reg_Store_In PRIMARY KEY CLUSTERED (ID ASC)
    );
END
GO

-- 2.3. Cấu hình máy nhựa nghiền
IF OBJECT_ID('dbo.Mate_Config_Machine_Regrind', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.Mate_Config_Machine_Regrind(
        KmDim varchar(20) NULL,
        Grade varchar(50) NULL,
        Color varchar(50) NULL,
        Machinee varchar(50) NULL,
        Sta bit NULL CONSTRAINT DF_Mate_Config_Machine_Regrind_Sta DEFAULT ((1)),
        Linee varchar(50) NULL
    );
END
GO

-- 2.4. Cấu hình PC tại cổng Gate (PLC / Camera / SaveImage)
IF OBJECT_ID('dbo.Mate_A_Gate_PC', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.Mate_A_Gate_PC(
        NamePC varchar(50) NULL,
        TypeGate varchar(50) NULL,
        Cam bit NULL,
        SaveImage varchar(200) NULL,
        IP_PLC varchar(50) NULL,
        Port_PLC varchar(50) NULL
    );
END
GO

-- 2.4c. Tank tồn trong kho (phục vụ OutGate)
-- (Lưu ý: bảng Mate_Config_Gate_ComPort được tách riêng ở DB [Material_Remote] trên Server JIG)
IF OBJECT_ID('dbo.Mate_B_Tank_In_Store', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.Mate_B_Tank_In_Store(
        ID_Tank varchar(50) NOT NULL,
        QtyIn float NULL,
        Author varchar(50) NULL,
        Sta bit NULL CONSTRAINT DF_Mate_B_Tank_In_Store_Sta DEFAULT ((1)),
        sTime datetime NULL CONSTRAINT DF_Mate_B_Tank_In_Store_sTime DEFAULT (getdate()),
        CONSTRAINT PK_Mate_B_Tank_In_Store PRIMARY KEY CLUSTERED (ID_Tank ASC)
    );
END
GO

-- 2.5. Lịch sử quẹt thẻ qua cổng Material
IF OBJECT_ID('dbo.Mate_B_His_Quet_The_Gate_Material', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.Mate_B_His_Quet_The_Gate_Material(
        ID int IDENTITY(1,1) NOT NULL,
        sTime datetime NULL CONSTRAINT DF_Mate_B_His_Quet_The_Gate_Material_sTime DEFAULT (getdate()),
        comPort varchar(50) NULL,
        name nvarchar(200) NULL,
        inOut varchar(50) NULL,
        CONSTRAINT PK_Mate_B_His_Quet_The_Gate_Material PRIMARY KEY CLUSTERED (ID ASC)
    );
END
GO

-- 2.6. Bảng bì & kiểm kê cuối tháng đi kèm app cân
IF OBJECT_ID('dbo.Mate_B_Pi_Bi', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.Mate_B_Pi_Bi(
        ID varchar(100) NOT NULL,
        Bi varchar(50) NULL,
        sTime datetime NULL CONSTRAINT DF_Mate_B_Pi_Bi_sTime DEFAULT (getdate()),
        CONSTRAINT PK_Mate_B_Pi_Bi PRIMARY KEY CLUSTERED (ID ASC)
    );
END
GO

IF OBJECT_ID('dbo.Mate_B_Inven_End_Of_Month', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.Mate_B_Inven_End_Of_Month(
        ID varchar(50) NOT NULL,
        Code varchar(50) NULL,
        Name nvarchar(50) NULL,
        Grade varchar(50) NULL,
        Color varchar(50) NULL,
        Bi varchar(50) NULL,
        Weight varchar(50) NULL,
        sTime datetime NULL CONSTRAINT DF_Mate_B_Inven_End_Of_Month_sTime DEFAULT (getdate()),
        CONSTRAINT PK_Mate_B_Inven_End_Of_Month PRIMARY KEY CLUSTERED (ID ASC)
    );
END
GO

/* ============================================================================
   PHẦN 3: INDEX PHỤ CHO STORE IN
   ============================================================================ */

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = 'ind_lot_no' AND object_id = OBJECT_ID('dbo.Mate_Store_In_New')
)
BEGIN
    CREATE NONCLUSTERED INDEX ind_lot_no ON dbo.Mate_Store_In_New (Lot_No ASC);
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = 'IX_Mate_Reg_Store_Ini_KmCode_Dim' AND object_id = OBJECT_ID('dbo.Mate_Reg_Store_In')
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_Mate_Reg_Store_Ini_KmCode_Dim
        ON dbo.Mate_Reg_Store_In (KmCode ASC, Dim ASC);
END
GO

/* ============================================================================
   PHẦN 4: STORED PROCEDURES CHO TOÀN BỘ LUỒNG STORE IN VER 02
   ============================================================================ */

-- 4.1. Lấy kế hoạch nhận nhựa ngày (Web PDA gọi khi mở màn hình Nhập kho)
CREATE OR ALTER PROCEDURE dbo.Mate_Get_Plan_Receiving
    @date varchar(30)
AS
BEGIN
    SET NOCOUNT ON;
    SELECT [PART_NO] AS part_no
          ,[VENDOR]
          ,[QTY_PLAN]
          ,[LOCATION]
          ,[DELIVERY_KEY]
          ,[DATE_DELIVERY]
          ,[TIME_DELIVERY]
          ,[STATUS]
          ,[ACT_QTY]
          ,[TIME_RECEIVE]
          ,[USER_RECEIVE]
          ,[REASON]
          ,[REMARK]
          ,[TIME_LATE]
          ,[ECN]
          ,[CREATE_TIME]
          ,[DIM]
    FROM dbo.Mate_Receiving_Data WITH (NOLOCK)
    WHERE DATE_DELIVERY = @date;
END
GO

-- 4.2. Web PDA đăng ký nhập kho nhựa mới (Qty = 0, isStoreIn = 0 chờ cân tại InGate; hỗ trợ khu FA)
CREATE OR ALTER PROCEDURE dbo.Mate_Input_Stock_Ver1
    @grade varchar(200),
    @idCode varchar(200),
    @colorCode varchar(200),
    @lotNo varchar(200),
    @weight varchar(200),
    @maNhua varchar(200),
    @Dim varchar(200),
    @author nvarchar(200)
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRANSACTION;
    BEGIN TRY
        IF NOT EXISTS (SELECT 1 FROM dbo.Mate_Store_In_New WHERE [ID] = @idCode)
        BEGIN
            DECLARE @fifoo int = 1, @loca varchar(200) = '', @loca1 varchar(200) = '';
            SELECT @fifoo = ISNULL([Fifoo], 1)
            FROM dbo.Mate_Current_Fifo
            WHERE [Mate_Code] = @maNhua;

            SELECT TOP 1 @loca = a.Loca, @loca1 = b.Location
            FROM dbo.Mate_Layout_Material AS a WITH (NOLOCK)
            JOIN dbo.Mate_Location AS b WITH (NOLOCK) ON a.Loca = b.Detail_Loca
            LEFT JOIN (
                SELECT SUM(a.Qty) AS Qty, a.ID_Location
                FROM dbo.Mate_Stock AS a WITH (NOLOCK)
                LEFT JOIN dbo.Mate_Store_In_New AS b WITH (NOLOCK) ON a.ID = b.ID
                WHERE b.Grade = @grade AND b.Color_Code = @colorCode AND a.Qty > 0
                GROUP BY ID_Location
            ) AS c ON c.ID_Location = a.Loca
            WHERE a.Grade = @grade AND a.Color = @colorCode AND c.Qty IS NULL
            ORDER BY b.Uu_Tien ASC;

            DECLARE @typee varchar(20) = '';
            SELECT TOP 1 @typee = ISNULL([Typee], '')
            FROM dbo.Mate_Master_Inform WITH (NOLOCK)
            WHERE [KM_Code] = @maNhua AND ISNULL(Dim, '') = ISNULL(@Dim, '');

            IF (@fifoo = 1)
                INSERT INTO dbo.Mate_Current_Fifo ([Mate_Code], [Fifoo]) VALUES (@maNhua, 2);
            ELSE
                UPDATE dbo.Mate_Current_Fifo SET [Fifoo] = [Fifoo] + 1 WHERE [Mate_Code] = @maNhua;

            IF (@loca <> '' AND @loca IS NOT NULL)
            BEGIN
                INSERT INTO dbo.Mate_Store_In_New ([ID], [ID_Master_Material], [Qty], [Lot_No], Grade, Color_Code, Author, Dim, isStoreIn)
                VALUES (@idCode, @maNhua, @weight, @lotNo, @grade, @colorCode, @author, @Dim, 0);

                INSERT INTO dbo.Mate_Stock ([ID], [Qty], Sta, Fifo, Conf_Location, Loca, Author)
                VALUES (@idCode, @weight, 'OK', @fifoo, @loca, @loca1, @author);

                SELECT @loca AS a;
            END
            ELSE IF (@typee = 'FA')
            BEGIN
                INSERT INTO dbo.Mate_Store_In_New ([ID], [ID_Master_Material], [Qty], [Lot_No], Grade, Color_Code, Author, Dim, isStoreIn)
                VALUES (@idCode, @maNhua, @weight, @lotNo, @grade, @colorCode, @author, @Dim, 0);

                INSERT INTO dbo.Mate_Stock ([ID], [Qty], Sta, Fifo, Conf_Location, Loca, ID_Location, Author)
                VALUES (@idCode, @weight, 'OK', @fifoo, 'FA', 'FA', 'FA', @author);

                SELECT 'FA' AS a;
            END
            ELSE
            BEGIN
                INSERT INTO dbo.Mate_Store_In_New ([ID], [ID_Master_Material], [Qty], [Lot_No], Grade, Color_Code, Author, Dim, isStoreIn)
                VALUES (@idCode, @maNhua, @weight, @lotNo, @grade, @colorCode, @author, @Dim, 0);

                INSERT INTO dbo.Mate_Stock ([ID], [Qty], Sta, Fifo, Conf_Location, Loca, ID_Location, Author)
                VALUES (@idCode, @weight, 'OK', @fifoo, 'OVER', 'OVER', 'OVER', @author);

                SELECT 'OVER' AS a;
            END
        END
        ELSE
        BEGIN
            SELECT 'EXISTS' AS a;
        END
        COMMIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        SELECT 'ERROR' AS a;
    END CATCH
END
GO

-- 4.3. Đồng bộ Mate_Input_Stock (nhập trực tiếp 1 bước nếu còn công cụ gọi cũ: isStoreIn = 1 + khu FA)
CREATE OR ALTER PROCEDURE dbo.Mate_Input_Stock
    @grade varchar(200),
    @idCode varchar(200),
    @colorCode varchar(200),
    @lotNo varchar(200),
    @weight varchar(200),
    @maNhua varchar(200),
    @Dim varchar(200),
    @author nvarchar(200)
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRANSACTION;
    BEGIN TRY
        IF NOT EXISTS (SELECT 1 FROM dbo.Mate_Store_In_New WHERE [ID] = @idCode)
        BEGIN
            DECLARE @fifoo int = 1, @loca varchar(200) = '', @loca1 varchar(200) = '';
            SELECT @fifoo = ISNULL([Fifoo], 1)
            FROM dbo.Mate_Current_Fifo
            WHERE [Mate_Code] = @maNhua;

            SELECT TOP 1 @loca = a.Loca, @loca1 = b.Location
            FROM dbo.Mate_Layout_Material AS a WITH (NOLOCK)
            JOIN dbo.Mate_Location AS b WITH (NOLOCK) ON a.Loca = b.Detail_Loca
            LEFT JOIN (
                SELECT SUM(a.Qty) AS Qty, a.ID_Location
                FROM dbo.Mate_Stock AS a WITH (NOLOCK)
                LEFT JOIN dbo.Mate_Store_In_New AS b WITH (NOLOCK) ON a.ID = b.ID
                WHERE b.Grade = @grade AND b.Color_Code = @colorCode AND a.Qty > 0
                GROUP BY ID_Location
            ) AS c ON c.ID_Location = a.Loca
            WHERE a.Grade = @grade AND a.Color = @colorCode AND c.Qty IS NULL
            ORDER BY b.Uu_Tien ASC;

            DECLARE @typee varchar(20) = '';
            SELECT TOP 1 @typee = ISNULL([Typee], '')
            FROM dbo.Mate_Master_Inform WITH (NOLOCK)
            WHERE [KM_Code] = @maNhua AND ISNULL(Dim, '') = ISNULL(@Dim, '');

            IF (@fifoo = 1)
                INSERT INTO dbo.Mate_Current_Fifo ([Mate_Code], [Fifoo]) VALUES (@maNhua, 2);
            ELSE
                UPDATE dbo.Mate_Current_Fifo SET [Fifoo] = [Fifoo] + 1 WHERE [Mate_Code] = @maNhua;

            IF (@loca <> '' AND @loca IS NOT NULL)
            BEGIN
                INSERT INTO dbo.Mate_Store_In_New ([ID], [ID_Master_Material], [Qty], [Lot_No], Grade, Color_Code, Author, Dim, isStoreIn)
                VALUES (@idCode, @maNhua, @weight, @lotNo, @grade, @colorCode, @author, @Dim, 1);

                INSERT INTO dbo.Mate_Stock ([ID], [Qty], Sta, Fifo, Conf_Location, Loca, Author)
                VALUES (@idCode, @weight, 'OK', @fifoo, @loca, @loca1, @author);

                SELECT @loca AS a;
            END
            ELSE IF (@typee = 'FA')
            BEGIN
                INSERT INTO dbo.Mate_Store_In_New ([ID], [ID_Master_Material], [Qty], [Lot_No], Grade, Color_Code, Author, Dim, isStoreIn)
                VALUES (@idCode, @maNhua, @weight, @lotNo, @grade, @colorCode, @author, @Dim, 1);

                INSERT INTO dbo.Mate_Stock ([ID], [Qty], Sta, Fifo, Conf_Location, Loca, ID_Location, Author)
                VALUES (@idCode, @weight, 'OK', @fifoo, 'FA', 'FA', 'FA', @author);

                SELECT 'FA' AS a;
            END
            ELSE
            BEGIN
                INSERT INTO dbo.Mate_Store_In_New ([ID], [ID_Master_Material], [Qty], [Lot_No], Grade, Color_Code, Author, Dim, isStoreIn)
                VALUES (@idCode, @maNhua, @weight, @lotNo, @grade, @colorCode, @author, @Dim, 1);

                INSERT INTO dbo.Mate_Stock ([ID], [Qty], Sta, Fifo, Conf_Location, Loca, ID_Location, Author)
                VALUES (@idCode, @weight, 'OK', @fifoo, 'OVER', 'OVER', 'OVER', @author);

                SELECT 'OVER' AS a;
            END
        END
        ELSE
        BEGIN
            SELECT 'EXISTS' AS a;
        END
        COMMIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        SELECT 'ERROR' AS a;
    END CATCH
END
GO

-- 4.4. Lấy danh sách bì pallet cho InGate
CREATE OR ALTER PROCEDURE dbo.Mate_A_Get_Master_Bi
AS
BEGIN
    SET NOCOUNT ON;
    SELECT * FROM dbo.Mate_Master_Pallet WITH (NOLOCK);
END
GO

-- 4.5. Lấy pallet nhựa mới đang chờ cân tại InGate (isStoreIn = 0)
-- Dùng LEFT JOIN Mate_Master_Pallet để vẫn trả thông tin kể cả khi chưa map ID_Type_Pallet
CREATE OR ALTER PROCEDURE dbo.Mate_Reg_Proc_Get_Inform_New_Mate
AS
BEGIN
    SET NOCOUNT ON;
    SELECT a.[ID_Master_Material]
          ,a.[Grade]
          ,a.[Color_Code]
          ,a.[Lot_No]
          ,a.[ID]
          ,a.[Dim]
          ,ISNULL(c.Weightt, 0) AS Weightt
    FROM dbo.Mate_Store_In_New AS a WITH (NOLOCK)
    LEFT JOIN dbo.Mate_Master_Inform AS b WITH (NOLOCK)
        ON a.ID_Master_Material = b.KM_Code AND ISNULL(a.Dim, '') = ISNULL(b.Dim, '')
    LEFT JOIN dbo.Mate_Master_Pallet AS c WITH (NOLOCK)
        ON TRY_CAST(b.ID_Type_Pallet AS int) = c.ID
    WHERE a.isStoreIn = 0
    ORDER BY a.sDate DESC;
END
GO

-- 4.6. Cổng cân InGate chốt nhập kho (NEW / REG)
CREATE OR ALTER PROCEDURE dbo.Mate_A_Gate_Store_In
    @ID_Km varchar(30),
    @Scale_Dim float,
    @ScaleActual float,
    @TypeBi nvarchar(50),
    @typee varchar(30)
AS
BEGIN
    SET NOCOUNT ON;
    IF (@typee = 'NEW')
    BEGIN
        DECLARE @time date, @dateStr varchar(8), @KM varchar(100) = '', @Dim varchar(100) = '',
                @qty float = 0, @qtyPlan float = 0;

        SET @time = CASE
            WHEN CAST(GETDATE() AS TIME) < '08:00:00'
                THEN DATEADD(DAY, -1, CAST(GETDATE() AS DATE))
            ELSE CAST(GETDATE() AS DATE)
        END;
        SET @dateStr = CONVERT(varchar(8), @time, 112);

        SELECT @KM = [ID_Master_Material], @Dim = ISNULL([Dim], '')
        FROM dbo.Mate_Store_In_New
        WHERE ID = @ID_Km;

        -- Khớp kế hoạch theo ngày nhận (hỗ trợ cả bản ghi chưa điền DIM)
        SELECT @qtyPlan = ISNULL(SUM(TRY_CONVERT(float, [QTY_PLAN])), 0)
        FROM dbo.Mate_Receiving_Data WITH (NOLOCK)
        WHERE (DATE_DELIVERY = @dateStr OR [CREATE_TIME] >= CAST(@time AS datetime))
          AND PART_NO = @KM
          AND (ISNULL(DIM, '') = '' OR DIM = @Dim);

        IF (@qtyPlan = 0)
        BEGIN
            SELECT 'NOPLAN' AS a;
            RETURN;
        END

        SELECT @qty = ISNULL(SUM(Qty), 0)
        FROM dbo.Mate_Store_In_New WITH (NOLOCK)
        WHERE sDate >= CAST(@time AS datetime)
          AND [ID_Master_Material] = @KM
          AND ISNULL([Dim], '') = @Dim
          AND isStoreIn = 1;

        IF (@qty + @Scale_Dim > @qtyPlan)
        BEGIN
            SELECT 'NG' AS a;
            RETURN;
        END

        UPDATE dbo.Mate_Stock
        SET Qty = @Scale_Dim
        WHERE ID = @ID_Km;

        UPDATE dbo.Mate_Store_In_New
        SET Qty = @Scale_Dim,
            isStoreIn = 1,
            QtyActual = @ScaleActual,
            type_Bi = @TypeBi
        WHERE ID = @ID_Km;

        SELECT 'OK' AS a;
        RETURN;
    END

    IF (@typee = 'REG')
    BEGIN
        SELECT 'OK' AS a;
        RETURN;
    END
END
GO

-- 4.7. Các proc phục vụ trạm cân nhựa nghiền (RegrindStore) & quét QR nhựa nghiền tại InGate
CREATE OR ALTER PROCEDURE dbo.Mate_Reg_Store_In_Proc
    @ID nvarchar(200),
    @Name nvarchar(200),
    @Code varchar(50),
    @Mc varchar(50),
    @Grade varchar(50),
    @Color varchar(50),
    @Qty varchar(50),
    @Km varchar(50),
    @Dim varchar(50),
    @locKimLoai varchar(50)
AS
BEGIN
    SET NOCOUNT ON;
    INSERT INTO dbo.Mate_Reg_Store_In (ID, [KmCode], [Dim], [Grade], [Color], [Qty], [Mc], [Code], [Name], locKimLoai)
    VALUES (@ID, @Km, @Dim, @Grade, @Color, @Qty, @Mc, @Code, @Name, @locKimLoai);
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_Reg_Proc_Check_Inform_Qr_Bag
    @Qr varchar(100)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @KmCode varchar(50), @Dim varchar(50);

    SELECT @KmCode = KmCode, @Dim = Dim
    FROM dbo.Mate_Reg_Store_In WITH (NOLOCK)
    WHERE [ID] = @Qr;

    SELECT Grade, Color, KmCode, Dim, ISNULL(SUM(Qty), 0) AS Qty, COUNT(ID) AS QtyBag
    FROM dbo.Mate_Reg_Store_In WITH (NOLOCK)
    WHERE KmCode = @KmCode AND Dim = @Dim AND LotIn IS NULL
    GROUP BY Grade, Color, KmCode, Dim;
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_Reg_Get_Data_Scale_Bag
    @from1 datetime,
    @to1 datetime,
    @mc varchar(10),
    @grade varchar(50),
    @color varchar(50)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @from datetime, @to datetime;

    SET @from = DATEADD(HOUR, 8, CAST(CAST(@from1 AS DATE) AS DATETIME));
    SET @to   = DATEADD(HOUR, 8, CAST(DATEADD(DAY, 1, CAST(@to1 AS DATE)) AS DATETIME));

    IF (@mc <> '' AND @grade <> '' AND @color <> '')
    BEGIN
        SELECT KmCode AS [KM Code], Dim AS DIM, Grade, Color, Qty, MC, [Name], CONVERT(VARCHAR(19), sTime, 120) AS [Time]
        FROM dbo.Mate_Reg_Store_In WITH (NOLOCK)
        WHERE sTime >= @from AND sTime <= @to
        ORDER BY sTime DESC;
    END
    ELSE IF (@mc <> '')
    BEGIN
        SELECT KmCode AS [KM Code], Dim AS DIM, Grade, Color, Qty, MC, [Name], CONVERT(VARCHAR(19), sTime, 120) AS [Time]
        FROM dbo.Mate_Reg_Store_In WITH (NOLOCK)
        WHERE sTime >= @from AND sTime <= @to AND MC = @mc AND Grade LIKE '%' + @grade + '%' AND Color LIKE '%' + @color + '%'
        ORDER BY sTime DESC;
    END
    ELSE
    BEGIN
        SELECT KmCode AS [KM Code], Dim AS DIM, Grade, Color, Qty, MC, [Name], CONVERT(VARCHAR(19), sTime, 120) AS [Time]
        FROM dbo.Mate_Reg_Store_In WITH (NOLOCK)
        WHERE sTime >= @from AND sTime <= @to AND Grade LIKE '%' + @grade + '%' AND Color LIKE '%' + @color + '%'
        ORDER BY sTime DESC;
    END
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_Get_Material_Inform
AS
BEGIN
    SET NOCOUNT ON;
    SELECT a.KM_Code, a.Dim, a.Grade, a.Color, a.Color_Name, b.Machinee AS Mc, a.TypeMate
    FROM dbo.Mate_Master_Inform AS a WITH (NOLOCK)
    JOIN dbo.Mate_Config_Machine_Regrind AS b WITH (NOLOCK)
        ON CONCAT(a.KM_Code, a.Dim) = b.KmDim
    WHERE b.Sta = 1;
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_Check_QR_Nhua_Cu
    @QR varchar(50)
AS
BEGIN
    SET NOCOUNT ON;
    SELECT * FROM dbo.Mate_Reg_Store_In WITH (NOLOCK) WHERE ID = @QR;
END
GO

-- 4.8. Lấy danh sách User quẹt thẻ tại Gate / Kho nghiền (tương thích cả Mate_User của CTS lẫn MOMSDDB)
CREATE OR ALTER PROCEDURE dbo.Mate_User_Gate_Material
    @system varchar(20) = ''
AS
BEGIN
    SET NOCOUNT ON;
    IF (@system = '')
    BEGIN
        SELECT ISNULL(b.Name, a.name) AS Name,
               ISNULL(b.Code, a.code) AS Code,
               ISNULL(b.IDCard, a.detectKeyCode) AS IDCard,
               a.keyCode
        FROM dbo.Mate_User AS a WITH (NOLOCK)
        LEFT JOIN MOMSDDB.dbo.HR_NHANVIEN AS b WITH (NOLOCK) ON a.code = b.Code;
    END
    ELSE IF (@system = 'kho_nghien')
    BEGIN
        SELECT ISNULL(b.Name, a.name) AS Name,
               ISNULL(b.Code, a.code) AS Code,
               ISNULL(b.IDCard, a.detectKeyCode) AS IDCard,
               a.keyCode
        FROM dbo.Mate_User AS a WITH (NOLOCK)
        LEFT JOIN MOMSDDB.dbo.HR_NHANVIEN AS b WITH (NOLOCK) ON a.code = b.Code;
    END
END
GO

-- 4.9. Proc cho OutGate & OutputTank (bỏ scan Dryer + hỗ trợ cân bì ESP32 + xuất Tank ra)
IF COL_LENGTH('dbo.Mate_B_Tank_In_Store', 'QtyOut') IS NULL
    ALTER TABLE dbo.Mate_B_Tank_In_Store ADD QtyOut float NULL, QtyNet float NULL, AuthorOut varchar(50) NULL, sTimeOut datetime NULL;
GO

CREATE OR ALTER PROCEDURE dbo.Mate_OutputTank
    @Tank varchar(100),
    @Dry varchar(100),
    @Mch varchar(100),
    @total varchar(100),
    @ID varchar(100),
    @GradeBag varchar(100),
    @ColorBag varchar(100),
    @code nvarchar(100),
    @typee varchar(100)
AS
BEGIN
    SET NOCOUNT ON;
    IF (@typee = 'nguyen')
    BEGIN
        UPDATE dbo.Mate_Info_Tank SET [ID] = @ID, Qty = @total WHERE Tank = @Tank;
        UPDATE dbo.Mate_Stock SET Qty = Qty - TRY_CAST(@total AS float) WHERE ID = @ID;
        UPDATE dbo.Mate_MC_Dry_Tank
        SET [ID_Tank] = @Tank,
            [ID_Dry] = CASE WHEN NULLIF(LTRIM(RTRIM(ISNULL(@Dry, ''))), '') IS NOT NULL THEN @Dry ELSE [ID_Dry] END
        WHERE [ID_Machine] = @Mch;

        INSERT INTO dbo.Mate_His_Input_Tank ([ID_In], [Qty], [Author], Typee, ID_Tank, ID_Dry, MC)
        VALUES (@ID, @total, @code, @typee, @Tank, NULLIF(LTRIM(RTRIM(ISNULL(@Dry, ''))), ''), @Mch);
        SELECT 1 AS a;
    END
    ELSE
    BEGIN
        UPDATE dbo.Mate_Stock_Again SET Qty = Qty - TRY_CAST(@total AS float) WHERE ID_Old = @ID;
        UPDATE dbo.Mate_MC_Dry_Tank
        SET [ID_Tank] = @Tank,
            [ID_Dry] = CASE WHEN NULLIF(LTRIM(RTRIM(ISNULL(@Dry, ''))), '') IS NOT NULL THEN @Dry ELSE [ID_Dry] END
        WHERE [ID_Machine] = @Mch;
        INSERT INTO dbo.Mate_His_Input_Tank ([ID_In], [Qty], [Author], Typee) VALUES (@ID, @total, @code, @typee);
        SELECT 2 AS a;
    END
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_B_Load_Tank_Inform
    @Tank varchar(50)
AS
BEGIN
    SET NOCOUNT ON;
    SELECT
        a.Tank,
        ISNULL(a.ID, '') AS ID,
        ISNULL(b.Grade, '') AS Grade,
        ISNULL(b.Color_Code, '') AS Color_Code,
        ISNULL(a.Qty, 0) AS QtyOutput,
        ISNULL(s.QtyIn, ISNULL(a.totalQty, 0)) AS TareQty,
        ISNULL(s.QtyIn, ISNULL(a.totalQty, 0)) + ISNULL(a.Qty, 0) AS totalQty,
        ISNULL(s.Author, '') AS AuthorIn,
        ISNULL(s.Sta, 0) AS InStore
    FROM dbo.Mate_Info_Tank AS a WITH (NOLOCK)
    LEFT JOIN dbo.Mate_Store_In_New AS b WITH (NOLOCK) ON a.ID = b.ID
    LEFT JOIN dbo.Mate_B_Tank_In_Store AS s WITH (NOLOCK) ON a.Tank = s.ID_Tank
    WHERE a.Tank = @Tank;
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_B_Tank_Nhap_Kho
    @Tank varchar(50),
    @Scale varchar(50),
    @code varchar(50)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @scaleVal float = ISNULL(TRY_CAST(@Scale AS float), 0);

    IF EXISTS (SELECT 1 FROM dbo.Mate_B_Tank_In_Store WHERE ID_Tank = @Tank)
        UPDATE dbo.Mate_B_Tank_In_Store
        SET QtyIn = @scaleVal, Author = @code, Sta = 1, sTime = GETDATE(),
            QtyOut = NULL, QtyNet = NULL, AuthorOut = NULL, sTimeOut = NULL
        WHERE ID_Tank = @Tank;
    ELSE
        INSERT INTO dbo.Mate_B_Tank_In_Store (ID_Tank, QtyIn, Author, Sta, sTime)
        VALUES (@Tank, @scaleVal, @code, 1, GETDATE());

    UPDATE dbo.Mate_Info_Tank SET totalQty = @scaleVal WHERE Tank = @Tank;
    SELECT '1' AS a;
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_B_Tank_Out_Kho
    @Tank varchar(50),
    @Scale varchar(50),
    @code varchar(50),
    @ID varchar(100) = ''
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @grossVal float = ISNULL(TRY_CAST(@Scale AS float), 0);
    DECLARE @tareVal  float = 0;
    DECLARE @pdaQty   float = 0;

    SELECT TOP 1 @tareVal = ISNULL(QtyIn, 0) FROM dbo.Mate_B_Tank_In_Store WITH (NOLOCK) WHERE ID_Tank = @Tank;
    SELECT TOP 1 @pdaQty  = ISNULL(Qty, 0), @tareVal = CASE WHEN @tareVal > 0 THEN @tareVal ELSE ISNULL(totalQty, 0) END
    FROM dbo.Mate_Info_Tank WITH (NOLOCK) WHERE Tank = @Tank;

    DECLARE @netQty float = ROUND(@grossVal - @tareVal, 2);
    IF @netQty < 0 SET @netQty = 0;

    IF EXISTS (SELECT 1 FROM dbo.Mate_B_Tank_In_Store WHERE ID_Tank = @Tank)
        UPDATE dbo.Mate_B_Tank_In_Store
        SET Sta = 0, QtyOut = @grossVal, QtyNet = @netQty, AuthorOut = @code, sTimeOut = GETDATE()
        WHERE ID_Tank = @Tank;
    ELSE
        INSERT INTO dbo.Mate_B_Tank_In_Store (ID_Tank, QtyIn, Author, Sta, sTime, QtyOut, QtyNet, AuthorOut, sTimeOut)
        VALUES (@Tank, @tareVal, @code, 0, GETDATE(), @grossVal, @netQty, @code, GETDATE());

    SELECT 'OK' AS a, @tareVal AS TareQty, @grossVal AS GrossQty, @netQty AS NetQty, @pdaQty AS PdaQty;
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_B_Load_Master_Tank
AS
BEGIN
    SET NOCOUNT ON;
    SELECT
        LTRIM(RTRIM(Tank)) AS Tank,
        ISNULL(LTRIM(RTRIM(Type_Tank)), '') AS Type_Tank,
        CAST(ROUND(ISNULL(Qty, 0), 1) AS DECIMAL(10, 1)) AS MasterQty
    FROM dbo.Mate_Master_Tank WITH (NOLOCK)
    WHERE NULLIF(LTRIM(RTRIM(Tank)), '') IS NOT NULL
    ORDER BY ISNULL(Stt, 9999), LTRIM(RTRIM(Tank));
END
GO

-- 4.10. Seed dữ liệu mặc định cho bảng bì Pallet (nếu đang trống)
IF OBJECT_ID('dbo.Mate_Master_Pallet', 'U') IS NOT NULL
   AND NOT EXISTS (SELECT 1 FROM dbo.Mate_Master_Pallet)
BEGIN
    INSERT INTO dbo.Mate_Master_Pallet (Type_Pallet, Weightt) VALUES (N'Pallet Gỗ', 20.0);
    INSERT INTO dbo.Mate_Master_Pallet (Type_Pallet, Weightt) VALUES (N'Pallet Nhựa', 15.0);
END
GO

USE [MaterialVer03];
GO
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
IF OBJECT_ID(N'dbo.Mate_A_Gate_PC', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_A_Gate_PC](
	[NamePC] [varchar](50) NULL,
	[TypeGate] [varchar](50) NULL,
	[Cam] [bit] NULL,
	[SaveImage] [varchar](200) NULL,
	[IP_PLC] [varchar](50) NULL,
	[Port_PLC] [varchar](50) NULL
) ON [PRIMARY]
END
GO
IF OBJECT_ID(N'dbo.Mate_B_His_In_Out_Tank', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_B_His_In_Out_Tank](
	[ID] [int] IDENTITY(1,1) NOT NULL,
	[ID_Tank] [varchar](50) NULL,
	[sTime] [datetime] NULL,
	[In_Out] [varchar](50) NULL,
	[Author] [nvarchar](200) NULL,
	[Qty] [float] NULL,
 CONSTRAINT [PK_Mate_B_His_In_Out_Tank] PRIMARY KEY CLUSTERED 
(
	[ID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
END
GO
IF OBJECT_ID(N'dbo.Mate_B_His_Quet_The_Gate_Material', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_B_His_Quet_The_Gate_Material](
	[ID] [int] IDENTITY(1,1) NOT NULL,
	[sTime] [datetime] NULL,
	[comPort] [varchar](50) NULL,
	[name] [nvarchar](200) NULL,
	[inOut] [varchar](50) NULL,
 CONSTRAINT [PK_Mate_B_His_Quet_The_Out_Gate] PRIMARY KEY CLUSTERED 
(
	[ID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
END
GO
IF OBJECT_ID(N'dbo.Mate_B_Inven_End_Of_Month', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_B_Inven_End_Of_Month](
	[ID] [varchar](50) NOT NULL,
	[Code] [varchar](50) NULL,
	[Name] [nvarchar](50) NULL,
	[Grade] [varchar](50) NULL,
	[Color] [varchar](50) NULL,
	[Bi] [varchar](50) NULL,
	[Weight] [varchar](50) NULL,
	[sTime] [datetime] NULL,
 CONSTRAINT [PK_Mate_B_Inven_End_Of_Month] PRIMARY KEY CLUSTERED 
(
	[ID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
END
GO
IF OBJECT_ID(N'dbo.Mate_B_Pi_Bi', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_B_Pi_Bi](
	[ID] [varchar](100) NOT NULL,
	[Bi] [varchar](50) NULL,
	[sTime] [datetime] NULL,
 CONSTRAINT [PK_Mate_B_Pi_Bi] PRIMARY KEY CLUSTERED 
(
	[ID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
END
GO
IF OBJECT_ID(N'dbo.Mate_B_Tank_In_Store', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_B_Tank_In_Store](
	[ID_Tank] [varchar](50) NOT NULL,
	[QtyIn] [float] NULL,
	[Author] [varchar](50) NULL,
	[Sta] [bit] NULL,
	[sTime] [datetime] NULL,
 CONSTRAINT [PK_Mate_B_Tank_In_Store] PRIMARY KEY CLUSTERED 
(
	[ID_Tank] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
END
GO
IF OBJECT_ID(N'dbo.Mate_Config_Machine_Regrind', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_Config_Machine_Regrind](
	[KmDim] [varchar](20) NULL,
	[Grade] [varchar](50) NULL,
	[Color] [varchar](50) NULL,
	[Machinee] [varchar](50) NULL,
	[Sta] [bit] NULL,
	[Linee] [varchar](50) NULL
) ON [PRIMARY]
END
GO
IF OBJECT_ID(N'dbo.Mate_Differ_Receive_Material', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_Differ_Receive_Material](
	[ID] [int] IDENTITY(1,1) NOT NULL,
	[KM_Code] [varchar](50) NULL,
	[Dim] [varchar](50) NULL,
	[QtyPlan] [float] NULL,
	[QtyIn] [float] NULL,
	[Datee] [varchar](50) NULL,
	[Pic_Confirm] [varchar](50) NULL,
	[Time_Pic] [datetime] NULL,
	[Mgr_Confirm] [varchar](50) NULL,
	[Time_Mgr] [datetime] NULL,
 CONSTRAINT [PK_Mate_Differ_Receive_Material] PRIMARY KEY CLUSTERED 
(
	[ID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
END
GO
IF OBJECT_ID(N'dbo.Mate_His_Stock_Timely', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_His_Stock_Timely](
	[ID] [bigint] IDENTITY(1,1) NOT NULL,
	[Grade] [varchar](50) NULL,
	[Color] [varchar](50) NULL,
	[KM_Code] [varchar](50) NULL,
	[Timee] [datetime] NULL,
	[sTime] [datetime] NULL,
	[Qty] [float] NULL,
	[Dim] [varchar](50) NULL,
 CONSTRAINT [PK_Mate_His_Stock_Timely] PRIMARY KEY CLUSTERED 
(
	[ID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
END
GO
IF OBJECT_ID(N'dbo.Mate_Inven', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_Inven](
	[Datee] [varchar](50) NOT NULL,
	[sTime] [datetime] NULL,
	[Number] [int] NULL,
	[Author] [varchar](50) NULL,
 CONSTRAINT [PK_Mate_Inven] PRIMARY KEY CLUSTERED 
(
	[Datee] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
END
GO
IF OBJECT_ID(N'dbo.Mate_Inven_Stock', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_Inven_Stock](
	[ID] [int] IDENTITY(1,1) NOT NULL,
	[Grade] [varchar](50) NULL,
	[Color] [varchar](50) NULL,
	[Datee] [varchar](50) NULL,
	[sTime] [datetime] NULL,
	[author] [nvarchar](100) NULL,
	[Qty] [float] NULL,
	[KMCode] [varchar](50) NULL,
	[Dim] [varchar](50) NULL,
	[Reason] [nvarchar](200) NULL,
 CONSTRAINT [PK_Mate_Inven_Stock] PRIMARY KEY CLUSTERED 
(
	[ID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
END
GO
IF OBJECT_ID(N'dbo.Mate_Master_Pallet', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_Master_Pallet](
	[ID] [int] IDENTITY(1,1) NOT NULL,
	[Type_Pallet] [nvarchar](50) NULL,
	[Weightt] [float] NULL,
 CONSTRAINT [PK_Mate_Master_Pallet] PRIMARY KEY CLUSTERED 
(
	[ID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
END
GO
IF OBJECT_ID(N'dbo.Mate_Reg_Store_In', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_Reg_Store_In](
	[ID] [varchar](30) NOT NULL,
	[KmCode] [varchar](30) NULL,
	[Dim] [varchar](30) NULL,
	[Grade] [varchar](30) NULL,
	[Color] [varchar](30) NULL,
	[Qty] [float] NULL,
	[Mc] [varchar](30) NULL,
	[Code] [varchar](30) NULL,
	[Name] [nvarchar](200) NULL,
	[LotIn] [varchar](30) NULL,
	[sTime] [datetime] NULL,
	[locKimLoai] [varchar](30) NULL,
	[isOut] [bit] NULL,
	[timeOut] [datetime] NULL,
 CONSTRAINT [PK_Mate_Reg_Store_In] PRIMARY KEY CLUSTERED 
(
	[ID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
END
GO
IF OBJECT_ID(N'dbo.Mate_Supply_Mate_In_Store', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_Supply_Mate_In_Store](
	[ID] [int] IDENTITY(1,1) NOT NULL,
	[ID_Plan] [varchar](50) NULL,
	[Tank] [varchar](50) NULL,
	[Mc] [varchar](50) NULL,
	[QtyOut] [float] NULL,
	[QtyPlan] [float] NULL,
	[Bag] [varchar](200) NULL,
	[Typee] [varchar](50) NULL,
	[Author] [nvarchar](100) NULL,
	[sTime] [datetime] NULL,
	[ID_Pallet] [varchar](20) NULL,
	[isOut] [bit] NULL,
	[QrBag] [varchar](max) NULL,
 CONSTRAINT [PK_Mate_Supply_Mate_In_Store] PRIMARY KEY CLUSTERED 
(
	[ID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
END
GO
IF OBJECT_ID(N'dbo.Mate_Supply_Tank_Plan', N'U') IS NULL
BEGIN
CREATE TABLE [dbo].[Mate_Supply_Tank_Plan](
	[ID] [int] IDENTITY(1,1) NOT NULL,
	[LotNo] [varchar](50) NULL,
	[Qty] [float] NULL,
	[sTime] [datetime] NULL,
	[Author] [nvarchar](200) NULL,
	[Tank] [varchar](50) NULL,
	[ID_Pallet] [varchar](50) NULL,
	[MC] [varchar](50) NULL,
	[Typee] [varchar](50) NULL,
	[TypeMate] [varchar](50) NULL,
 CONSTRAINT [PK_Mate_Supply_Tank_Plan] PRIMARY KEY CLUSTERED 
(
	[ID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
END
GO
IF COL_LENGTH('dbo.Mate_Reg_Store_In', 'isOut') IS NULL
    ALTER TABLE dbo.Mate_Reg_Store_In ADD isOut bit NULL CONSTRAINT DF_Mate_Reg_Store_In_isOut DEFAULT ((0));
IF COL_LENGTH('dbo.Mate_Reg_Store_In', 'timeOut') IS NULL
    ALTER TABLE dbo.Mate_Reg_Store_In ADD timeOut datetime NULL;
GO
UPDATE dbo.Mate_Reg_Store_In SET isOut = 0 WHERE isOut IS NULL;
GO
IF COL_LENGTH('dbo.Mate_Supply_Mate_In_Store', 'ID_Pallet') IS NULL
    ALTER TABLE dbo.Mate_Supply_Mate_In_Store ADD ID_Pallet varchar(20) NULL;
IF COL_LENGTH('dbo.Mate_Supply_Mate_In_Store', 'isOut') IS NULL
    ALTER TABLE dbo.Mate_Supply_Mate_In_Store ADD isOut bit NULL CONSTRAINT DF_Mate_Supply_Mate_In_Store_isOut DEFAULT ((0));
IF COL_LENGTH('dbo.Mate_Supply_Mate_In_Store', 'QrBag') IS NULL
    ALTER TABLE dbo.Mate_Supply_Mate_In_Store ADD QrBag varchar(max) NULL;
GO
UPDATE dbo.Mate_Supply_Mate_In_Store SET isOut = 0 WHERE isOut IS NULL;
GO
-- Proc Ver03: dbo.Mate_A_Get_Master_Bi
CREATE OR ALTER PROCEDURE [dbo].[Mate_A_Get_Master_Bi]
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;

    -- Insert statements for procedure here
	select * from dbo.[Mate_Master_Pallet]
END
GO
-- Proc Ver03: dbo.Mate_B_Load_Tank_Inform
-- [Mate_B_Load_Tank_Inform] 'Tank_3', 'Ngoai'

CREATE OR ALTER PROCEDURE [dbo].[Mate_B_Load_Tank_Inform]
	@Tank varchar(50),
	@typee varchar(20)
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
	if(@typee = 'NGOAI')
		begin
			select 0 as QtyOut, a.Tank, b.Grade, b.Color_Code, 0 as totalQty from dbo.[Mate_Info_Tank] as a 
			left join dbo.[Mate_Store_In_New] as b on a.ID = b.ID
			where a.Tank = @Tank
			return
		end

	select isnull(tb1.QtyOut,0) as QtyOut, tb2.Tank, tb2.Grade, tb2.Color_Code, isnull(tb2.totalQty,0) as totalQty from 
  (select isnull(sum(QtyOut),0) as QtyOut, Tank from dbo.[Mate_Supply_Mate_In_Store]
  where Tank = @Tank and isOut = 0
  group by Tank) as tb1
  right join
  (select a.Tank, b.Grade, b.Color_Code, isnull(a.totalQty,0) as totalQty from dbo.[Mate_Info_Tank] as a 
  left join dbo.[Mate_Store_In_New] as b on a.ID = b.ID
    where a.Tank = @Tank) as tb2 on tb1.Tank = tb2.Tank
END
GO
-- Proc Ver03: dbo.Mate_B_Tank_Nhap_Kho
CREATE OR ALTER PROCEDURE [dbo].[Mate_B_Tank_Nhap_Kho]
	@Tank varchar(50), 
	@Scale varchar(50), 
	@code nvarchar(50)
AS
BEGIN
	SET NOCOUNT ON;

	-- insert into dbo.[Mate_B_Tank_In_Store] (ID_Tank, QtyIn, Author) values (@Tank, @Scale, @code)

	update dbo.[Mate_Info_Tank] set totalQty = @Scale, Loca = 'Trong' where Tank = @Tank
	select '1' as a
	--declare @sta bit
	--select @sta = Sta from dbo.[Mate_B_Tank_In_Store] where ID_Tank = @Tank
	--if(@sta = 0)
	--	begin
	--		update dbo.[Mate_B_Tank_In_Store] set QtyIn = @Scale, Author = @code, Sta = 1 where ID_Tank = @Tank
	--		select '1' as a
	--	end
	--else if(@sta is null)
	--	begin
	--		insert into dbo.[Mate_B_Tank_In_Store] (ID_Tank, QtyIn, Author) values (@Tank, @Scale, @code)
	--		select '1' as a
	--	end
	--else
	--	begin
	--		select '2' as a
	--	end
END
GO
-- Proc Ver03: dbo.Mate_B_Tank_Out_Kho
-- Mate_B_Tank_Out_Kho 'Tank_1', N'Chung Trần', '200', '115'

CREATE OR ALTER PROCEDURE [dbo].[Mate_B_Tank_Out_Kho]
	@Tank varchar(50),
	@name nvarchar(50),
	@scale varchar(50), 
	@weightOut float
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
	-- SET TRANSACTION ISOLATION LEVEL SERIALIZABLE
	BEGIN TRANSACTION
		begin try
			declare @dsds varchar(max) = ''
			declare @ID int, @QrBag varchar(max) = '', @ID_Pallet varchar(max) = '', @qtyOutID float, @mc varchar(50) = '', @type varchar(50)
			DECLARE db_cursor_type CURSOR FOR select ID from dbo.[Mate_Supply_Mate_In_Store] where Tank = @Tank and isOut = 0
			
			OPEN db_cursor_type  
			FETCH NEXT FROM db_cursor_type INTO @ID
			WHILE @@FETCH_STATUS = 0  
			BEGIN
				set @QrBag = ''
				set @ID_Pallet = ''
				set @type = ''

				select @QrBag = isnull(QrBag,''), @ID_Pallet = isnull(ID_Pallet,''), @qtyOutID = isnull([QtyOut],0), @mc = [Mc] from dbo.[Mate_Supply_Mate_In_Store] where ID = @ID
				if(@QrBag <> '')
					begin
						set @type = 'nghien'
						set @dsds = 'update dbo.[Mate_Reg_Store_In] set isOut = 1, [timeOut] = getdate() where ID in ('+@QrBag+')'
						exec (@dsds)
					end
				if(@ID_Pallet <> '')
					begin
						set @type = 'nguyen'
						update dbo.[Mate_Stock] set Qty = Qty - @qtyOutID where ID = @ID_Pallet
					end
				insert into dbo.[Mate_His_Input_Tank] ([ID_In],[Qty],[Author],[ID_Tank],[MC], Typee) values (@ID_Pallet, @qtyOutID, @name, @Tank, @mc, @type)
				
				FETCH NEXT FROM db_cursor_type INTO @ID 
			END 

			CLOSE db_cursor_type  
			DEALLOCATE db_cursor_type

			update dbo.[Mate_Supply_Mate_In_Store] set isOut = 1 where Tank = @Tank and isOut = 0
			if(@ID_Pallet <> '')
				begin
					update dbo.[Mate_Info_Tank] set Qty = @weightOut, totalQty = 0, Loca = 'Ngoai', ID = @ID_Pallet where Tank = @Tank
				end
			else
				begin
					update dbo.[Mate_Info_Tank] set Qty = @weightOut, totalQty = 0, Loca = 'Ngoai' where Tank = @Tank
				end

			COMMIT;
            SELECT 'OK' AS a;
		end try
		BEGIN CATCH
			IF CURSOR_STATUS('global','db_cursor_type') >= 0 CLOSE db_cursor_type; IF CURSOR_STATUS('global','db_cursor_type') >= -1 DEALLOCATE db_cursor_type; IF @@TRANCOUNT > 0 ROLLBACK; SELECT 'NG' AS a, ERROR_MESSAGE() AS ErrMsg;
			--IF CURSOR_STATUS('global', 'db_cursor_type') >= -1
			--BEGIN
			--	IF CURSOR_STATUS('global', 'db_cursor_type') >= 0
			--		CLOSE db_cursor_type;

			--	DEALLOCATE db_cursor_type;
			--END

			--IF @@TRANCOUNT > 0
			--	IF CURSOR_STATUS('global','db_cursor_type') >= 0 CLOSE db_cursor_type; IF CURSOR_STATUS('global','db_cursor_type') >= -1 DEALLOCATE db_cursor_type; IF @@TRANCOUNT > 0 ROLLBACK; SELECT 'NG' AS a, ERROR_MESSAGE() AS ErrMsg; TRANSACTION;

			--SELECT
			--	ERROR_NUMBER() AS ErrorNumber,
			--	ERROR_MESSAGE() AS ErrorMessage,
			--	ERROR_LINE() AS ErrorLine,
			--	ERROR_PROCEDURE() AS ErrorProcedure;
		END CATCH
END
GO
-- Proc Ver03: dbo.Mate_Check_LotSx
CREATE OR ALTER PROCEDURE [dbo].[Mate_Check_LotSx]
	@mc varchar(50)
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
	select 1
END
GO
-- Proc Ver03: dbo.Mate_Check_Mch_Supply_Material
-- exec [Mate_Check_Mch_Supply_Material] 'A7', '108629', 0  exec [Mate_Check_Mch_Supply_Material] 'A7', '108629', 1

CREATE OR ALTER PROCEDURE [dbo].[Mate_Check_Mch_Supply_Material]
	@mc varchar(100),
	@ID varchar(20),
	@supply int
AS
BEGIN
	SET NOCOUNT ON;

	/* ============================================================
	1. LẤY THÔNG TIN MATERIAL
	============================================================ */
	DECLARE @temp TABLE
	(
		part_no NVARCHAR(50),
		die_no NVARCHAR(10),
		grade NVARCHAR(50),
		colour_code NVARCHAR(50),
		order_code NVARCHAR(50),
		dim NVARCHAR(50),
 
		part_weight DECIMAL(18,3),
		runner_weight DECIMAL(18,3),
		cavity DECIMAL(18,0),
		shot_weight DECIMAL(18,3),
		[runner_weight/1pcs] DECIMAL(18,3)
	);
 
	INSERT INTO @temp
	EXEC dbo.summary_general_infomation_web '', '1';

	DECLARE @now DATETIME = GETDATE();

	if (@supply = 0) -- 0 là cấp trực tiếp
		begin
			SELECT FORMAT(start_time, 'yyyyMMddHHmmss') as id, 
				part_no, part_die_no,
				CONVERT(varchar(5), start_time, 108) AS start_time1,
				CONVERT(varchar(5), end_time, 108) AS end_time1,
				QtyBySlot =
					ISNULL(qty08h10h,0)
				  + ISNULL(qty10h12h,0)
				  + ISNULL(qty12h14h,0)
				  + ISNULL(qty14h16h,0)
				  + ISNULL(qty16h18h,0)
				  + ISNULL(qty18h20h,0)
				  + ISNULL(qty20h22h,0)
				  + ISNULL(qty22h00h,0)
				  + ISNULL(qty00h02h,0)
				  + ISNULL(qty02h04h,0)
				  + ISNULL(qty04h06h,0)
				  + ISNULL(qty06h08h,0)
			into #temp2
			FROM [MOMCDB].dbo.PLAN_INFO
			WHERE mch_id = @mc
			AND @now BETWEEN start_time AND end_time

			-- check không có kế hoạch tại thời điểm này
			if((select count(id) from #temp2) = 0)
				begin
					select 'EMPTY' as aaa
					return
				end

			select 'OK' as aaa, a.id, a.part_die_no, a.part_no, a.start_time1 as start_time, a.end_time1 as end_time, a.QtyBySlot, isnull(g.QtyOut, 0) as QtyOuted, b.order_code, b.dim, b.grade, b.colour_code as color_code, CAST(CEILING((b.shot_weight * a.QtyBySlot)/b.cavity) AS INT) as qtyNhua from #temp2 as a
			join @temp as b on a.part_no = b.part_no and a.part_die_no = b.die_no
			join (
				select a.ID_Master_Material, a.Dim from dbo.[Mate_Store_In_New] as a
				join dbo.[Mate_Stock] as b on a.ID = b.ID
				where a.ID = @ID and b.Qty > 0
			) as vvv on vvv.ID_Master_Material = b.order_code and vvv.Dim = b.dim
			left join (
				select sum(QtyOut) as QtyOut, ID_Plan from dbo.Mate_Supply_Mate_In_Store where ID_Plan = (select id from #temp2) and Mc = @mc group by ID_Plan, Mc
			) as g on g.ID_Plan = a.id

			drop table #temp2
			return
		end

		SELECT TOP 1
			FORMAT(start_time,'yyyyMMddHHmmss') AS id,
			part_no,
			part_die_no,
			CONVERT(varchar(5), start_time, 108) AS start_time1,
			CONVERT(varchar(5), end_time, 108) AS end_time1,
			QtyBySlot =
				  ISNULL(qty08h10h,0)
				+ ISNULL(qty10h12h,0)
				+ ISNULL(qty12h14h,0)
				+ ISNULL(qty14h16h,0)
				+ ISNULL(qty16h18h,0)
				+ ISNULL(qty18h20h,0)
				+ ISNULL(qty20h22h,0)
				+ ISNULL(qty22h00h,0)
				+ ISNULL(qty00h02h,0)
				+ ISNULL(qty02h04h,0)
				+ ISNULL(qty04h06h,0)
				+ ISNULL(qty06h08h,0)
			into #temp1
		FROM [MOMCDB].dbo.PLAN_INFO
		WHERE mch_id = @mc
		  AND start_time > @now
		ORDER BY start_time;
		
		select 'OK' as aaa, a.id, a.part_die_no, a.part_no, a.start_time1 as start_time, a.end_time1 as end_time, a.QtyBySlot, isnull(g.QtyOut, 0) as QtyOuted, b.order_code, b.dim, b.grade, b.colour_code as color_code, CAST(CEILING((b.shot_weight * a.QtyBySlot)/b.cavity) AS INT) as qtyNhua from #temp1 as a
		join @temp as b on a.part_no = b.part_no and a.part_die_no = b.die_no
		join (
			select a.ID_Master_Material, a.Dim from dbo.[Mate_Store_In_New] as a
			join dbo.[Mate_Stock] as b on a.ID = b.ID
			where a.ID = @ID and b.Qty > 0
		) as vvv on vvv.ID_Master_Material = b.order_code and vvv.Dim = b.dim
		left join (
			select sum(QtyOut) as QtyOut, ID_Plan from dbo.Mate_Supply_Mate_In_Store where ID_Plan = (select id from #temp1) and Mc = @mc group by ID_Plan, Mc
		) as g on g.ID_Plan = a.id

		drop table #temp1
		return
END

-- [Mate_Check_Mch_Supply_Material] 'A7', '107161'
GO
-- Proc Ver03: dbo.Mate_Check_Mch_Supply_Material_Nhua_Cu
-- exec [Mate_Check_Mch_Supply_Material_Nhua_Cu] 'A7', 0  exec [Mate_Check_Mch_Supply_Material_Nhua_Cu] 'A7', 1

CREATE OR ALTER PROCEDURE [dbo].[Mate_Check_Mch_Supply_Material_Nhua_Cu]
	@mc varchar(100),
	@supply int
AS
BEGIN
	SET NOCOUNT ON;
	declare @heSo float = 0.25
	/* ============================================================
	1. LẤY THÔNG TIN MATERIAL
	============================================================ */
	DECLARE @temp TABLE
	(
		part_no NVARCHAR(50),
		die_no NVARCHAR(10),
		grade NVARCHAR(50),
		colour_code NVARCHAR(50),
		order_code NVARCHAR(50),
		dim NVARCHAR(50),
 
		part_weight DECIMAL(18,3),
		runner_weight DECIMAL(18,3),
		cavity DECIMAL(18,0),
		shot_weight DECIMAL(18,3),
		[runner_weight/1pcs] DECIMAL(18,3)
	);
 
	INSERT INTO @temp
	EXEC dbo.summary_general_infomation_web '', '1';

	DECLARE @now DATETIME = GETDATE();

	if (@supply = 0) -- 0 là cấp trực tiếp
		begin
			SELECT FORMAT(start_time, 'yyyyMMddHHmmss') as id, 
				part_no, part_die_no,
				CONVERT(varchar(5), start_time, 108) AS start_time1,
				CONVERT(varchar(5), end_time, 108) AS end_time1,
				QtyBySlot =
					ISNULL(qty08h10h,0)
				  + ISNULL(qty10h12h,0)
				  + ISNULL(qty12h14h,0)
				  + ISNULL(qty14h16h,0)
				  + ISNULL(qty16h18h,0)
				  + ISNULL(qty18h20h,0)
				  + ISNULL(qty20h22h,0)
				  + ISNULL(qty22h00h,0)
				  + ISNULL(qty00h02h,0)
				  + ISNULL(qty02h04h,0)
				  + ISNULL(qty04h06h,0)
				  + ISNULL(qty06h08h,0)
			into #temp2
			FROM [MOMCDB].dbo.PLAN_INFO
			WHERE mch_id = @mc
			AND @now BETWEEN start_time AND end_time
			
			-- check không có kế hoạch tại thời điểm này
			if((select count(id) from #temp2) = 0)
				begin
					select 'EMPTY' as a
					return
				end

			select 'OK' as aaa, a.id, a.part_die_no, a.part_no, a.start_time1 as start_time, a.end_time1 as end_time, a.QtyBySlot, isnull(g.QtyOut, 0) as QtyOuted, isnull(h.QtyOutOld, 0) as QtyOutOlded, b.order_code, b.dim, b.grade, b.colour_code as color_code, CAST(CEILING((b.shot_weight * a.QtyBySlot * @heSo)/b.cavity) AS INT) as qtyNhua from #temp2 as a
			join @temp as b on a.part_no = b.part_no and a.part_die_no = b.die_no
			left join (
				select sum(QtyOut) as QtyOut, ID_Plan from dbo.Mate_Supply_Mate_In_Store where ID_Plan = (select id from #temp2) and Mc = @mc group by ID_Plan, Mc
			) as g on g.ID_Plan = a.id
			left join (
				select sum(QtyOut) as QtyOutOld, ID_Plan from dbo.Mate_Supply_Mate_In_Store where ID_Plan = (select id from #temp2) and Mc = @mc and Typee = 'REGRIND' group by ID_Plan, Mc
			) as h on h.ID_Plan = a.id

			drop table #temp2
			return
		end

		SELECT TOP 1
			FORMAT(start_time,'yyyyMMddHHmmss') AS id,
			part_no,
			part_die_no,
			CONVERT(varchar(5), start_time, 108) AS start_time1,
			CONVERT(varchar(5), end_time, 108) AS end_time1,
			QtyBySlot =
				  ISNULL(qty08h10h,0)
				+ ISNULL(qty10h12h,0)
				+ ISNULL(qty12h14h,0)
				+ ISNULL(qty14h16h,0)
				+ ISNULL(qty16h18h,0)
				+ ISNULL(qty18h20h,0)
				+ ISNULL(qty20h22h,0)
				+ ISNULL(qty22h00h,0)
				+ ISNULL(qty00h02h,0)
				+ ISNULL(qty02h04h,0)
				+ ISNULL(qty04h06h,0)
				+ ISNULL(qty06h08h,0)
			into #temp1
		FROM [MOMCDB].dbo.PLAN_INFO
		WHERE mch_id = @mc
		  AND start_time > @now
		ORDER BY start_time;
		
		select 'OK' as aaa, a.id, a.part_die_no, a.part_no, a.start_time1 as start_time, a.end_time1 as end_time, a.QtyBySlot, isnull(g.QtyOut, 0) as QtyOuted, isnull(h.QtyOutOld, 0) as QtyOutOlded, b.order_code, b.dim, b.grade, b.colour_code as color_code, CAST(CEILING((b.shot_weight * a.QtyBySlot * @heSo)/b.cavity) AS INT) as qtyNhua from #temp1 as a
		join @temp as b on a.part_no = b.part_no and a.part_die_no = b.die_no
		left join (
			select sum(QtyOut) as QtyOut, ID_Plan from dbo.Mate_Supply_Mate_In_Store where ID_Plan = (select id from #temp1) and Mc = @mc group by ID_Plan, Mc
		) as g on g.ID_Plan = a.id
		left join (
			select sum(QtyOut) as QtyOutOld, ID_Plan from dbo.Mate_Supply_Mate_In_Store where ID_Plan = (select id from #temp1) and Mc = @mc and Typee = 'REGRIND' group by ID_Plan, Mc
		) as h on h.ID_Plan = a.id

		drop table #temp1
		return
END

-- [Mate_Check_Mch_Supply_Material_Nhua_Cu] 'A7', 0
GO
-- Proc Ver03: dbo.Mate_Check_QR_Nhua_Cu
CREATE OR ALTER PROCEDURE [dbo].[Mate_Check_QR_Nhua_Cu]
	@QR varchar(50)
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;

    select ID, Grade, Color, CAST(Qty AS DECIMAL(18,1)) AS Qty from dbo.[Mate_Reg_Store_In] where ID = @QR and isOut = 0
END
GO
-- Proc Ver03: dbo.Mate_Check_QR_Pallet
-- Mate_Check_QR_Pallet '20261024141859692'

CREATE OR ALTER PROCEDURE [dbo].[Mate_Check_QR_Pallet]
	@QR varchar(50)
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;

	SELECT
        q.Name,
        q.Grade,
        q.Color,
        m.KM_Code,
        m.Dim,
        q.sTime,
        q.Bi,
        q.Weight,
        x.Wei,
        x.QtyPallet
    FROM Mate_B_Inven_End_Of_Month q
    CROSS APPLY
    (
        SELECT
            SUM(CAST(Weight AS FLOAT)) AS Wei,
            COUNT(*) AS QtyPallet
        FROM Mate_B_Inven_End_Of_Month
        WHERE Grade = q.Grade
          AND Color = q.Color
    ) x
    LEFT JOIN Mate_Master_Inform m
        ON m.Grade = q.Grade
       AND m.Color = q.Color
    WHERE q.ID = @QR;
END
GO
-- Proc Ver03: dbo.Mate_Get_Material_Inform
CREATE OR ALTER PROCEDURE [dbo].[Mate_Get_Material_Inform]
	
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
	
    select a.KM_Code, a.Dim, a.Grade, a.Color, a.Color_Name, b.Machinee as Mc, a.TypeMate from dbo.[Mate_Master_Inform] as a
	join dbo.[Mate_Config_Machine_Regrind] as b on concat(a.KM_Code,a.Dim) = b.KmDim
	where b.Sta = 1

END
GO
-- Proc Ver03: dbo.Mate_Get_Plan_Receiving
CREATE OR ALTER PROCEDURE [dbo].[Mate_Get_Plan_Receiving]
	@date varchar(30)
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
	SELECT [PART_NO] as part_no
      ,[VENDOR]
      ,[QTY_PLAN]
      ,[LOCATION]
      ,[DELIVERY_KEY]
      ,[DATE_DELIVERY]
      ,[TIME_DELIVERY]
      ,[STATUS]
      ,[ACT_QTY]
      ,[TIME_RECEIVE]
      ,[USER_RECEIVE]
      ,[REASON]
      ,[REMARK]
      ,[TIME_LATE]
      ,[ECN]
      ,[CREATE_TIME]
      ,[DIM]  FROM dbo.[Mate_Receiving_Data] where DATE_DELIVERY = @date
END
GO
-- Proc Ver03: dbo.Mate_Load_Machine_Test
-- exec dbo.[Mate_Load_Machine] N'B4","B5","B6","B7","C1","C2","C3","C4","C5","C6","C7","D1","D2","D3","D4","D5","D6","D7","E1","E2","E3","E4","E5","E6","E7","E8","F1","F2","F3","F4","F5","F6","F7","F8","G1","G2","G3","G5","G6","G7","H1","H2","H3","H4","H5","H6","H7","K1","K2","K3","L1","L2","L3","L4","M3","M4","N3","N4","A6","A7'

-- exec dbo.[Mate_Load_Machine_Test] N'B2'

CREATE OR ALTER PROCEDURE [dbo].[Mate_Load_Machine_Test]
	@Machine varchar(max)
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
	declare @ssf table (mch varchar(50), sqll varchar(max))

	insert into @ssf
	select MCH_ID, CONCAT('select top 1 note from [JSWNET100DB].dbo.'
		, CASE
			WHEN mch_no < 10 THEN CONCAT('LOG_INFO0', CONVERT(VARCHAR(10), mch_no))
			ELSE CONCAT('LOG_INFO', CONVERT(VARCHAR(10), mch_no))
		END,' with (nolock) where (log_code = 1 or log_code = 5) and note <> '''' order by log_timestamp desc, log_info_id desc') 
	from [JSWNET100DB].dbo.machine_info
	union all
	select substring(ltrim(rtrim(mch_name)), 1, 2), CONCAT('select top 1 ltrim(rtrim(icnd_name)) from [192.168.66.178].[DB01_MCHLOG].dbo.'
		, CASE
			WHEN mch_id < 10 THEN CONCAT('SM07_000', CONVERT(VARCHAR(10), mch_id), 'ICND')
			ELSE CONCAT('SM07_00', CONVERT(VARCHAR(10), mch_id), 'ICND')
		END,' with (nolock) order by evt_date desc')
	from [192.168.66.178].[DB01_MCHLOG].dbo.SM01_MACHINE with (nolock) where mch_name != '' 
	union all
	select 'B2', ''
	union all
	select 'B3', ''
	declare @tbTemp table (mch varchar(50), PartNo varchar(100))

	declare @mchhh varchar(50), @partNoooo varchar(100), @dieNoooo varchar(100)
	declare @sds varchar(40), @sqlll nvarchar(max), @partNo varchar(100), @sqlCommand nvarchar(max)
	DECLARE db_cursor_type CURSOR FOR select mch from @ssf
	OPEN db_cursor_type  
	FETCH NEXT FROM db_cursor_type INTO @sds  
	WHILE @@FETCH_STATUS = 0  
	BEGIN 
		if(CHARINDEX(@sds, @Machine, 0) > 0)
			begin
				set @mchhh = ''
				set @partNoooo = ''
				set @dieNoooo = ''
				select @mchhh = isnull(MCH,''), @partNoooo = isnull(PartNo,''), @dieNoooo = isnull(DieNo,'') from dbo.[Mate_Config_Manual_Mch_Part_Die] where MCH = @sds and Sta = 1
				
				if(@mchhh <> '')
					begin
						insert into @tbTemp (PartNo, mch) values (concat(@partNoooo, '.', @dieNoooo), @mchhh)
					end
				else
					begin
						select @sqlll = sqll from @ssf where mch = @sds

						set @sqlCommand = N'set @partNo = (' + @sqlll +')'
						exec sp_executesql @sqlCommand, N'@partNo varchar(100) OUTPUT', @partNo OUTPUT
						--set @partNo = (SELECT top 1 strval FROM QR_MSD.dbo.Split(UPPER(@partNo),'.'))
						insert into @tbTemp (PartNo, mch) values (@partNo, @sds)
					end
				
			end
		FETCH NEXT FROM db_cursor_type INTO @sds 
	END 

	CLOSE db_cursor_type  
	DEALLOCATE db_cursor_type
	
	select c.MCH_Ton, c.MCH_Type, b.ID_Machine as MCH_ID, b.ID_Dry as Dry, b.ID_Tank as Tank, b.Row_Name, a.PartNo from @tbTemp as a
	right join dbo.Mate_MC_Dry_Tank as b with (nolock) on a.mch = b.ID_Machine
	left join [MOMSDDB].[dbo].[MCH_LIST] as c on a.mch = c.MCH_ID
	where MCH_Type is not null
	order by b.ID_Machine asc
END
GO
-- Proc Ver03: dbo.Mate_Record_Stock_2H
CREATE OR ALTER PROCEDURE [dbo].[Mate_Record_Stock_2H]
AS
BEGIN
	SET NOCOUNT ON;

	DECLARE @dateTime DATETIME = DATEADD(HOUR, DATEDIFF(HOUR, 0, DATEADD(MINUTE, 5, GETDATE())), 0);
	insert into Mate_His_Stock_Timely ([Timee], Qty, [Grade], Color, [KM_Code], Dim)
    select @dateTime, sum(a.Qty) as Qty, b.Grade, b.Color_Code, b.ID_Master_Material, isnull(b.Dim,'') from dbo.[Mate_Stock] as a
	left join dbo.[Mate_Store_In_New] as b on a.ID = b.ID
	--join dbo.[Mate_Master_Inform] as c on b.ID_Master_Material = c.KM_Code and b.Dim = c.Dim
	where a.Qty > 0 -- and c.Typee in ('MP')
	group by b.Grade, b.Color_Code, b.ID_Master_Material, b.Dim
END
GO
-- Proc Ver03: dbo.Mate_Reg_Get_Data_Pi_Bi
CREATE OR ALTER PROCEDURE [dbo].[Mate_Reg_Get_Data_Pi_Bi]
	@ID nvarchar(200)
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
	select Bi from dbo.[Mate_B_Pi_Bi] where ID = @ID
END
GO
-- Proc Ver03: dbo.Mate_Reg_Get_Data_Pi_End_Of_Month
CREATE OR ALTER PROCEDURE [dbo].[Mate_Reg_Get_Data_Pi_End_Of_Month]
	
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;

    select [ID]
      ,[Code]
      ,[Name] as [Tên]
      ,[Grade]
      ,[Color]
      ,[Bi] as [Bì]
      ,[Weight] as [Cân (KG)]
      ,CONVERT(VARCHAR(19), [sTime], 120) as sTime from dbo.[Mate_B_Inven_End_Of_Month]
	order by sTime desc
END
GO
-- Proc Ver03: dbo.Mate_Reg_Get_Data_Scale_Bag
CREATE OR ALTER PROCEDURE [dbo].[Mate_Reg_Get_Data_Scale_Bag] 
	@from1 datetime,
	@to1 datetime,
	@mc varchar(10),
	@grade varchar(50),
	@color varchar(50)
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
	
	declare @from datetime, @to datetime

	SET @from = DATEADD(HOUR, 8, CAST(CAST(@from1 AS DATE) AS DATETIME));
	SET @to = DATEADD(HOUR, 8, CAST(CAST(@to1 + 1 AS DATE) AS DATETIME));
	if(@mc <> '' and @grade <> '' and @color <> '')
		begin
			select KmCode as [KM Code], Dim as DIM, Grade, Color, Qty, MC, [Name], CONVERT(VARCHAR(19), sTime, 120) as [Time] from dbo.[Mate_Reg_Store_In] 
			where sTime >= @from and sTime <= @to
			order by sTime desc
		end
	else if(@mc <> '')
		begin
			select KmCode as [KM Code], Dim as DIM, Grade, Color, Qty, MC, [Name], CONVERT(VARCHAR(19), sTime, 120) as [Time] from dbo.[Mate_Reg_Store_In] 
			where sTime >= @from and sTime <= @to and MC = @mc and Grade like '%' + @grade +'%' and Color like '%' + @color +'%'
			order by sTime desc
		end
	else
		begin
			select KmCode as [KM Code], Dim as DIM, Grade, Color, Qty, MC, [Name], CONVERT(VARCHAR(19), sTime, 120) as [Time] from dbo.[Mate_Reg_Store_In] 
			where sTime >= @from and sTime <= @to and Grade like '%' + @grade +'%' and Color like '%' + @color +'%'
			order by sTime desc
		end
END
GO
-- Proc Ver03: dbo.Mate_Reg_Proc_Check_Inform_Qr_Bag
-- [Mate_Reg_Proc_Check_Inform_Qr_Bag] '20261219105000250'

CREATE OR ALTER PROCEDURE [dbo].[Mate_Reg_Proc_Check_Inform_Qr_Bag]
	@Qr varchar(100)
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
	
	declare @KmCode varchar(50), @Dim varchar(50)

	select @KmCode = KmCode, @Dim = Dim from dbo.[Mate_Reg_Store_In] where [ID] = @Qr 
	
    select Grade, Color, KmCode, Dim, isnull(Sum(Qty),0) as Qty, count(ID) as QtyBag from dbo.[Mate_Reg_Store_In] 
	where KmCode = @KmCode and Dim = @Dim and LotIn is null
	group by Grade, Color, KmCode, Dim
END
GO
-- Proc Ver03: dbo.Mate_Reg_Proc_Get_Inform_New_Mate
CREATE OR ALTER PROCEDURE [dbo].[Mate_Reg_Proc_Get_Inform_New_Mate]
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
	SELECT a.[ID_Master_Material]
      ,a.[Grade]
      ,a.[Color_Code]
      ,a.[Lot_No]
      ,a.[ID]
      ,a.[Dim]
      , c.Weightt
  FROM dbo.[Mate_Store_In_New] as a
  join dbo.[Mate_Master_Inform] as b on a.ID_Master_Material = b.KM_Code and a.Dim = b.Dim
  join dbo.Mate_Master_Pallet as c on b.ID_Type_Pallet = c.ID
  where a.isStoreIn = 0

END
GO
-- Proc Ver03: dbo.Mate_Reg_Store_In_Pi_End_Of_Month
CREATE OR ALTER PROCEDURE [dbo].[Mate_Reg_Store_In_Pi_End_Of_Month]
	@ID nvarchar(200),  
    @Code varchar(50), 
	@Name nvarchar(200),
    @Grade varchar(50), 
    @Color varchar(50), 
    @Qty varchar(50), 
    @Bi varchar(50)
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
	if((select count(*) from dbo.[Mate_Master_Inform] where Grade = @Grade and Color = @Color) > 0)
		begin
			insert into dbo.[Mate_B_Inven_End_Of_Month] (ID, Code, [Name], Grade, Color, [Weight], Bi) values (@ID, @Code, @Name, @Grade, @Color, @Qty, @Bi)
			select '1' as a
		end
	
	select '2' as a
END
GO
-- Proc Ver03: dbo.Mate_Reg_Store_In_Pi_Scale_Bi
CREATE OR ALTER PROCEDURE [dbo].[Mate_Reg_Store_In_Pi_Scale_Bi]
	@ID nvarchar(200),  
    @Bi varchar(50)
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
    
	insert into dbo.Mate_B_Pi_Bi (ID, Bi) values (@ID, @Bi)

END
GO
-- Proc Ver03: dbo.Mate_Reg_Store_In_Proc
CREATE OR ALTER PROCEDURE [dbo].[Mate_Reg_Store_In_Proc]
	@ID nvarchar(200), 
	@Name nvarchar(200), 
    @Code varchar(50), 
    @Mc varchar(50), 
    @Grade varchar(50), 
    @Color varchar(50), 
    @Qty varchar(50), 
    @Km varchar(50), 
    @Dim varchar(50), 
    @locKimLoai varchar(50)
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;

    -- Insert statements for procedure here
	insert into dbo.[Mate_Reg_Store_In] (ID, [KmCode],[Dim],[Grade],[Color],[Qty],[Mc],[Code],[Name], locKimLoai) 
    values (@ID, @Km, @Dim, @Grade, @Color, @Qty, @Mc, @Code, @Name, @locKimLoai)
END
GO
-- Proc Ver03: dbo.Mate_Up_Form_Nhua_Cu
-- exec dbo.Mate_Up_Form_Nhua_Cu N'', '106944', 'A7', 'TANK_112', '10', '42', '2*47X119T1', 'VIRGIN', '20261111063000'

CREATE OR ALTER PROCEDURE [dbo].[Mate_Up_Form_Nhua_Cu]
	@author nvarchar(200), 
	@mc varchar(50), 
	@Tank varchar(50), 
	@qtyOut float, 
	@qtyPlan varchar(20), 
	@detailBag varchar(max), 
	@type varchar(20), 
	@ID_Plan varchar(40)
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
	insert into dbo.Mate_Supply_Mate_In_Store ([ID_Plan]
      ,[Tank]
      ,[Mc]
      ,[QtyOut]
      ,[QtyPlan]
      ,QrBag
      ,[Typee]
      ,[Author]) values (@ID_Plan,
	@Tank, 
	@mc, 
	@qtyOut, 
	@qtyPlan, 
	@detailBag, 
	@type
	,@author)
	-- select 1 as a

END
GO
-- Proc Ver03: dbo.Mate_Up_Form_Nhua_Moi
-- exec dbo.Mate_Up_Form_Cbi_Nhua N'', '106944', 'A7', 'TANK_112', '10', '42', '2*47X119T1', 'VIRGIN', '20261111063000'

CREATE OR ALTER PROCEDURE [dbo].[Mate_Up_Form_Nhua_Moi]
	@author nvarchar(200), 
	@ID varchar(50), 
	@mc varchar(50), 
	@Tank varchar(50), 
	@qtyOut float, 
	@qtyPlan varchar(20), 
	@detailBag varchar(max), 
	@type varchar(20), 
	@ID_Plan varchar(40)
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
	insert into dbo.Mate_Supply_Mate_In_Store ([ID_Plan], ID_Pallet
      ,[Tank]
      ,[Mc]
      ,[QtyOut]
      ,[QtyPlan]
      ,[Bag]
      ,[Typee]
      ,[Author]) values (@ID_Plan, @ID,
	@Tank, 
	@mc, 
	@qtyOut, 
	@qtyPlan, 
	@detailBag, 
	@type
	,@author)
	-- select 1 as a

	update dbo.[Mate_Info_Tank] set ID = @ID where Tank = @Tank
	
END
GO
-- Proc Ver03: dbo.Mate_View_Chart1
-- exec Mate_View_Chart1 '2026-12-01', '2026-12-03'

CREATE OR ALTER PROCEDURE [dbo].[Mate_View_Chart1]
	@sDate datetime,
	@eDate datetime
AS
BEGIN
	-- SET NOCOUNT ON added to prevent extra result sets from
	-- interfering with SELECT statements.
	SET NOCOUNT ON;
	select b.Grade, b.[Color_Code] as Color, sum(a.Qty) as Qty from dbo.[Mate_His_Input_Tank] as a
	join dbo.[Mate_Store_In_New] as b on Convert(nvarchar(20),a.ID_In) = Convert(nvarchar(20),b.ID)
	where a.sDate >= @sDate and a.sDate <= @eDate
	group by b.Grade, b.[Color_Code]
	order by Qty desc
END
GO
CREATE OR ALTER PROCEDURE dbo.Mate_B_Load_Inform_Kho
AS
BEGIN
    SET NOCOUNT ON;
    SELECT
        t.Tank AS [Tank],
        CAST(ROUND(ISNULL(t.totalQty, 0), 1) AS DECIMAL(10, 1)) AS [KL bì (Kg)],
        CAST(ROUND(ISNULL(s.QtyOut, 0), 1) AS DECIMAL(10, 1)) AS [Nhựa chờ ra (Kg)],
        ISNULL(s.Author, '') AS [Người thao tác],
        ISNULL(CONVERT(VARCHAR(16), s.LastTime, 120), '') AS [Cập nhật]
    FROM dbo.Mate_Info_Tank AS t WITH (NOLOCK)
    LEFT JOIN (
        SELECT Tank, SUM(ISNULL(QtyOut, 0)) AS QtyOut, MAX(Author) AS Author, MAX(sTime) AS LastTime
        FROM dbo.Mate_Supply_Mate_In_Store WITH (NOLOCK)
        WHERE ISNULL(isOut, 0) = 0
        GROUP BY Tank
    ) AS s ON t.Tank = s.Tank
    WHERE t.Loca = 'Trong' OR ISNULL(s.QtyOut, 0) > 0
    ORDER BY t.Tank;
END
GO

-- Default constraints cho isOut & sTime (Ver03)
IF NOT EXISTS (SELECT 1 FROM sys.default_constraints dc JOIN sys.columns c ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id WHERE dc.parent_object_id = OBJECT_ID('dbo.Mate_Supply_Mate_In_Store') AND c.name = 'isOut')
    ALTER TABLE dbo.Mate_Supply_Mate_In_Store ADD CONSTRAINT DF_Mate_Supply_Mate_In_Store_isOut DEFAULT ((0)) FOR isOut;
IF NOT EXISTS (SELECT 1 FROM sys.default_constraints dc JOIN sys.columns c ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id WHERE dc.parent_object_id = OBJECT_ID('dbo.Mate_Supply_Mate_In_Store') AND c.name = 'sTime')
    ALTER TABLE dbo.Mate_Supply_Mate_In_Store ADD CONSTRAINT DF_Mate_Supply_Mate_In_Store_sTime DEFAULT (GETDATE()) FOR sTime;
IF NOT EXISTS (SELECT 1 FROM sys.default_constraints dc JOIN sys.columns c ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id WHERE dc.parent_object_id = OBJECT_ID('dbo.Mate_Reg_Store_In') AND c.name = 'isOut')
    ALTER TABLE dbo.Mate_Reg_Store_In ADD CONSTRAINT DF_Mate_Reg_Store_In_isOut DEFAULT ((0)) FOR isOut;
IF NOT EXISTS (SELECT 1 FROM sys.default_constraints dc JOIN sys.columns c ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id WHERE dc.parent_object_id = OBJECT_ID('dbo.Mate_Reg_Store_In') AND c.name = 'sTime')
    ALTER TABLE dbo.Mate_Reg_Store_In ADD CONSTRAINT DF_Mate_Reg_Store_In_sTime DEFAULT (GETDATE()) FOR sTime;
GO

-- Updated Ver03 proc signature: dbo.Mate_View_KHSX_Nhua
-- exec Mate_View_KHSX_Nhua '2026-08-28'

CREATE OR ALTER PROCEDURE [dbo].[Mate_View_KHSX_Nhua]
	@Date datetime
AS
BEGIN
    SET NOCOUNT ON;
    CREATE TABLE #PartInfo
    (
        part_no             VARCHAR(50),
        part_name           VARCHAR(50),
        part_weight         DECIMAL(38,3),
        runner_weight       DECIMAL(18,3),
        cavity              DECIMAL(18,0),
        shot_weight         DECIMAL(18,3),
    );
    insert into #PartInfo
    select distinct part_no, part_name, part_weight, runner_weight, cavity, shot_weight from [Material_Control_System].dbo.part_list_new
    
    ;WITH Src AS
    (
        SELECT
            p.mch_id,
            p.part_no,
            s.SlotName,
            s.Qty
        FROM [MOMCDB].[dbo].[PLAN_INFO] p
        CROSS APPLY
        (
            VALUES
            ('08h10h', p.qty08h10h),
            ('10h12h', p.qty10h12h),
            ('12h14h', p.qty12h14h),
            ('14h16h', p.qty14h16h),
            ('16h18h', p.qty16h18h),
            ('18h20h', p.qty18h20h),
            ('20h22h', p.qty20h22h),
            ('22h00h', p.qty22h00h),
            ('00h02h', p.qty00h02h),
            ('02h04h', p.qty02h04h),
            ('04h06h', p.qty04h06h),
            ('06h08h', p.qty06h08h)
        ) s(SlotName, Qty)
        WHERE p.date_short = @Date
    ),
    Agg AS
    (
        SELECT
            s.mch_id,
            s.SlotName,
            SUM(ISNULL(s.Qty,0)) Qty,

            STUFF
            (
                (
                    SELECT DISTINCT
                        '/' + s2.part_no
                    FROM Src s2
                    WHERE s2.mch_id = s.mch_id
                      AND s2.SlotName = s.SlotName
                      AND s2.Qty IS NOT NULL
                    FOR XML PATH('')
                )
                ,1,1,''
            ) AS PartNo,

            STUFF
            (
                (
                    SELECT DISTINCT
                        '/' + ISNULL(TRY_CONVERT(varchar(30), pi.part_weight),'')
                    FROM Src s2
                    INNER JOIN #PartInfo pi
                        ON pi.part_no = s2.part_no
                    WHERE s2.mch_id = s.mch_id
                      AND s2.SlotName = s.SlotName
                      AND s2.Qty IS NOT NULL
                    FOR XML PATH('')
                )
                ,1,1,''
            ) AS PartName

        FROM Src s
        GROUP BY
            s.mch_id,
            s.SlotName
    )

    SELECT *
    FROM Agg
    ORDER BY
        mch_id,
        SlotName;

    DROP TABLE #PartInfo;
END
GO

-- Updated Ver03 proc signature: dbo.summary_general_infomation_web
CREATE OR ALTER PROCEDURE [dbo].[summary_general_infomation_web]
    @part VARCHAR(100) = '',
    @function VARCHAR(100) = ''
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @use_filter BIT =
        CASE
            WHEN NULLIF(LTRIM(RTRIM(@part)), '') IS NULL THEN 0
            ELSE 1
        END;

    DECLARE @temp TABLE
    (
        part_no      NVARCHAR(50),
        die_no       NVARCHAR(10),
        status       INT,
        ecn_no       NVARCHAR(50),
        history      NVARCHAR(10),
        revision     NVARCHAR(10),
        malt_log_id  NVARCHAR(10)
    );

    INSERT INTO @temp
    (
        part_no,
        die_no,
        status,
        ecn_no,
        history,
        revision,
        malt_log_id
    )
    SELECT
        p.part_no,
        d.die_no,
        p.status,
        d.ecn_no,
        d.history,
        d.revision,
        p.matl_log_id
    FROM [Material_Control_System].dbo.part_approve_log p
    INNER JOIN [Material_Control_System].dbo.die_revision d
        ON p.part_no = d.part_no
    WHERE @use_filter = 0
       OR p.part_no LIKE '%' + @part + '%';


    /* ============================================================
       FUNCTION = '1'
       ============================================================ */
    IF ISNULL(@function, '') = '1'
    BEGIN

        ;WITH q AS
        (
            SELECT
                a.part_no,
                a.die_no,

                c.unit_no,
                c.part_name,
                c.model,
                c.eol,
                c.part_type,
                c.mch_type,

                b.cylinder,
                b.dry_temp,
                b.dry_time,
                b.type,
                b.grade,
                b.colour_code,
                b.colour_name,
                b.order_code,
                b.dim,
                b.special_matl,

                d.name AS supplier_name,

                (
                    SELECT ap.par_name
                    FROM [Material_Control_System].dbo.ap_param ap
                    WHERE ap.par_type = 'manufacturer'
                      AND ap.par_value = b.manufacture
                ) AS manufacture,

                c.regrind_act,
                c.drawing,

                base_thickness_raw = TRY_CONVERT(FLOAT,   NULLIF(REPLACE(LTRIM(RTRIM(c.base_thickness)), ',', '.'), '')),
                part_weight_raw    = TRY_CONVERT(DECIMAL(38,12), NULLIF(REPLACE(LTRIM(RTRIM(c.part_weight)),    ',', '.'), '')),
                runner_weight_raw  = TRY_CONVERT(DECIMAL(38,12), NULLIF(REPLACE(LTRIM(RTRIM(c.runner_weight)),  ',', '.'), '')),
                cavity_raw         = TRY_CONVERT(DECIMAL(38,12), NULLIF(LTRIM(RTRIM(c.cavity)),  '')),
                shot_weight_raw    = TRY_CONVERT(DECIMAL(38,12), NULLIF(REPLACE(LTRIM(RTRIM(c.shot_weight)),    ',', '.'), '')),
                cycle_time_raw     = TRY_CONVERT(DECIMAL(38,12), NULLIF(REPLACE(LTRIM(RTRIM(c.cycle_time)),     ',', '.'), '')),
                matl_consume_raw   = TRY_CONVERT(DECIMAL(38,12), NULLIF(REPLACE(LTRIM(RTRIM(c.matl_consume)),   ',', '.'), '')),
                dry_time_raw       = TRY_CONVERT(DECIMAL(38,12), NULLIF(LTRIM(RTRIM(b.dry_time)), '')),

                flammability_text = b.flammability,

                b.regrind_machine,
                a.revision,
                a.history,
                a.ecn_no,
                b.matl_log_id,
                b.matl_same

            FROM @temp a

            INNER JOIN [Material_Control_System].dbo.material_approve_log b
                ON a.malt_log_id = b.matl_log_id
               AND a.status = 1
               AND b.status = 1

            INNER JOIN [Material_Control_System].dbo.part_list_new c
                ON c.part_no = a.part_no

            LEFT JOIN [Material_Control_System].dbo.vendor d
                ON d.vendor_id = b.supplier_id
        )

        SELECT
                q.part_no,
                q.die_no,

                q.grade,
                q.colour_code,
                q.order_code,
                q.dim,

            part_weight    = CAST(ROUND(q.part_weight_raw,   3) AS DECIMAL(18,3)),
            runner_weight  = CAST(ROUND(q.runner_weight_raw, 3) AS DECIMAL(18,3)),
            cavity         = CAST(ROUND(q.cavity_raw,        0) AS DECIMAL(18,0)),
            shot_weight    = CAST(ROUND(q.shot_weight_raw,   3) AS DECIMAL(18,3)),

            [runner_weight/1pcs] =
                CASE WHEN q.cavity_raw IS NULL OR q.cavity_raw = 0
                     THEN NULL
                     ELSE CAST(ROUND(q.runner_weight_raw / q.cavity_raw, 3) AS DECIMAL(18,3))
                END
        FROM q
        ORDER BY q.model;

        RETURN;
    END;


    /* ============================================================
       FUNCTION = ''
       GIỮ NGUYÊN SELECT CŨ
       ============================================================ */

    ;WITH q AS
    (
        SELECT
            a.part_no,
            a.die_no,
            c.unit_no,
            c.part_name,
            c.model,
            c.eol,
            c.part_type,
            c.mch_type,

            b.cylinder,
            b.dry_temp,
            b.dry_time,
            b.type,
            b.grade,
            b.colour_code,
            b.colour_name,
            b.order_code,
            b.dim,
            b.special_matl,

            d.name AS supplier_name,

            (
                SELECT ap.par_name
                FROM [Material_Control_System].dbo.ap_param ap
                WHERE ap.par_type = 'manufacturer'
                  AND ap.par_value = b.manufacture
            ) AS manufacture,

            c.regrind_act,
            c.drawing,

            base_thickness_raw = TRY_CONVERT(FLOAT,   NULLIF(REPLACE(LTRIM(RTRIM(c.base_thickness)), ',', '.'), '')),
            part_weight_raw    = TRY_CONVERT(DECIMAL(38,12), NULLIF(REPLACE(LTRIM(RTRIM(c.part_weight)),    ',', '.'), '')),
            runner_weight_raw  = TRY_CONVERT(DECIMAL(38,12), NULLIF(REPLACE(LTRIM(RTRIM(c.runner_weight)),  ',', '.'), '')),
            cavity_raw         = TRY_CONVERT(DECIMAL(38,12), NULLIF(LTRIM(RTRIM(c.cavity)),  '')),
            shot_weight_raw    = TRY_CONVERT(DECIMAL(38,12), NULLIF(REPLACE(LTRIM(RTRIM(c.shot_weight)),    ',', '.'), '')),
            cycle_time_raw     = TRY_CONVERT(DECIMAL(38,12), NULLIF(REPLACE(LTRIM(RTRIM(c.cycle_time)),     ',', '.'), '')),
            matl_consume_raw   = TRY_CONVERT(DECIMAL(38,12), NULLIF(REPLACE(LTRIM(RTRIM(c.matl_consume)),   ',', '.'), '')),
            dry_time_raw       = TRY_CONVERT(DECIMAL(38,12), NULLIF(LTRIM(RTRIM(b.dry_time)), '')),

            flammability_text = b.flammability,

            b.regrind_machine,
            a.revision,
            a.history,
            a.ecn_no,
            b.matl_log_id,
            b.matl_same

        FROM @temp a

        INNER JOIN [Material_Control_System].dbo.material_approve_log b
            ON a.malt_log_id = b.matl_log_id
           AND a.status = 1
           AND b.status = 1

        INNER JOIN [Material_Control_System].dbo.part_list_new c
            ON c.part_no = a.part_no

        LEFT JOIN [Material_Control_System].dbo.vendor d
            ON d.vendor_id = b.supplier_id
    )

    SELECT
        ROW_NUMBER() OVER (ORDER BY q.model) AS stt,

        q.part_no,
        q.die_no,
        q.unit_no,
        q.part_name,
        q.model,
        q.eol,
        q.part_type,
        q.mch_type,

        q.cylinder,
        q.dry_temp,
        q.dry_time,
        q.type,
        q.grade,
        q.colour_code,
        q.colour_name,
        q.order_code,
        q.dim,
        q.special_matl,
        q.supplier_name,
        q.manufacture,

        q.regrind_act,
        q.drawing,

        base_thickness = CAST(ROUND(q.base_thickness_raw, 3) AS DECIMAL(18,3)),

            -- flammability để nguyên (text); nếu cần số, tạo thêm cột TRY_CONVERT bên cạnh.
            flammability   = q.flammability_text,

            part_weight    = CAST(ROUND(q.part_weight_raw,   3) AS DECIMAL(18,3)),
            runner_weight  = CAST(ROUND(q.runner_weight_raw, 3) AS DECIMAL(18,3)),
            cavity         = CAST(ROUND(q.cavity_raw,        0) AS DECIMAL(18,0)),
            shot_weight    = CAST(ROUND(q.shot_weight_raw,   3) AS DECIMAL(18,3)),

            [runner_weight/1pcs] =
                CASE WHEN q.cavity_raw IS NULL OR q.cavity_raw = 0
                     THEN NULL
                     ELSE CAST(ROUND(q.runner_weight_raw / q.cavity_raw, 3) AS DECIMAL(18,3))
                END,

            cycle_time       = CAST(ROUND(q.cycle_time_raw,   3) AS DECIMAL(18,3)),
            matl_consume_1h  = CAST(ROUND(q.matl_consume_raw, 3) AS DECIMAL(18,3)),

            feed_time_tank_100 =
                CAST(ROUND( CAST(100 AS DECIMAL(18,3)) / NULLIF(q.matl_consume_raw, 0), 3) AS DECIMAL(18,3)),

            feed_time_tank_200 =
                CAST(ROUND( CAST(200 AS DECIMAL(18,3)) / NULLIF(q.matl_consume_raw, 0), 3) AS DECIMAL(18,3)),

            matl_consume = CAST(ROUND( q.matl_consume_raw * q.dry_time_raw, 3) AS DECIMAL(18,3)),

        dryer_use =
        (
            SELECT x.remark
            FROM [Material_Control_System].dbo.ap_param x
            WHERE x.par_type = 'condition_chose_dryer'
              AND (q.matl_consume_raw * q.dry_time_raw)
                    >= TRY_CONVERT(INT, x.par_name)
              AND (q.matl_consume_raw * q.dry_time_raw)
                    < TRY_CONVERT(INT, x.par_value)
        ),

        q.regrind_machine,
        q.revision,
        q.history,
        q.ecn_no,
        q.matl_log_id,
        q.matl_same

    FROM q
    ORDER BY q.model;

END
GO

-- Override Mate_Check_Mch_Supply_Material* to read plan from Mate_Calc_Daily_Part_Resin_Quota (auto-strip MAY_ prefix)
CREATE OR ALTER PROCEDURE [dbo].[Mate_Check_Mch_Supply_Material]
    @mc varchar(100),
    @ID varchar(20),
    @supply int,
    @planDate date = NULL
AS
BEGIN
    SET NOCOUNT ON;

    -- Chuẩn hóa mã máy: bỏ tiền tố MAY_ / MAY- / MCH_ / MCH- (VD: MAY_A01 -> A01, MAY_A1 -> A01)
    DECLARE @mcClean NVARCHAR(100) = UPPER(LTRIM(RTRIM(ISNULL(@mc, ''))));
    IF @mcClean LIKE N'MAY[_-]%' SET @mcClean = SUBSTRING(@mcClean, 5, 100);
    ELSE IF @mcClean LIKE N'MCH[_-]%' SET @mcClean = SUBSTRING(@mcClean, 5, 100);
    IF LEN(@mcClean) = 2 AND SUBSTRING(@mcClean, 2, 1) LIKE N'[0-9]'
        SET @mcClean = LEFT(@mcClean, 1) + N'0' + RIGHT(@mcClean, 1);

    DECLARE @now DATETIME = GETDATE();
    DECLARE @effDate DATE = ISNULL(@planDate,
        CASE WHEN CAST(@now AS TIME) < '08:00:00'
             THEN DATEADD(DAY, -1, CAST(@now AS DATE))
             ELSE CAST(@now AS DATE)
        END);

    -- Trên máy test dùng bản backup cũ (không có kế hoạch trong 7 ngày gần nhất), tự lùi về ngày kế hoạch mới nhất
    IF @planDate IS NULL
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

    -- Lấy thông tin Pallet đang quét
    DECLARE @palOrderCode NVARCHAR(100) = N'',
            @palDim       NVARCHAR(50)  = N'',
            @palGrade     NVARCHAR(100) = N'',
            @palColor     NVARCHAR(100) = N'';

    SELECT TOP 1
        @palOrderCode = UPPER(LTRIM(RTRIM(ISNULL(a.ID_Master_Material, N'')))),
        @palDim       = LTRIM(RTRIM(ISNULL(a.Dim, N''))),
        @palGrade     = UPPER(LTRIM(RTRIM(ISNULL(a.Grade, N'')))),
        @palColor     = UPPER(LTRIM(RTRIM(ISNULL(a.Color_Code, N''))))
    FROM dbo.Mate_Store_In_New a WITH (NOLOCK)
    JOIN dbo.Mate_Stock b WITH (NOLOCK) ON a.ID = b.ID
    WHERE a.ID = @ID AND b.Qty > 0;

    IF OBJECT_ID('tempdb..#MateQuotaCallerResult') IS NOT NULL DROP TABLE #MateQuotaCallerResult;
    CREATE TABLE #MateQuotaCallerResult (
        PlanDate              DATE,
        MachineCode           NVARCHAR(50),
        PartNo                NVARCHAR(100),
        MoldCode              NVARCHAR(100),
        Grade                 NVARCHAR(100),
        Color                 NVARCHAR(100),
        OrderCode             NVARCHAR(100),
        AllApprovedMaterials  NVARCHAR(MAX),
        IsRunningOnMachineNow BIT,
        FirstStart            DATETIME,
        LastEnd               DATETIME,
        TotalPlannedPcs       INT,
        CalculatedKg          DECIMAL(12, 2),
        MaxAllowedKg          DECIMAL(12, 2),
        IssuedTodayKg         DECIMAL(12, 2)
    );

    EXEC dbo.Mate_Calc_Daily_Part_Resin_Quota @Ngay = @effDate, @May = @mcClean;

    -- Loại bỏ dòng chẩn đoán rỗng (khi máy không có kế hoạch / mã máy không tồn tại)
    DELETE FROM #MateQuotaCallerResult
    WHERE NULLIF(LTRIM(RTRIM(ISNULL(PartNo, N''))), N'') IS NULL
       OR ISNULL(CalculatedKg, 0) <= 0;

    IF NOT EXISTS (SELECT 1 FROM #MateQuotaCallerResult)
    BEGIN
        SELECT 'EMPTY' AS aaa;
        RETURN;
    END;

    ;WITH Matched AS (
        SELECT
            q.*,
            FORMAT(ISNULL(q.FirstStart, CAST(q.PlanDate AS DATETIME)), 'yyyyMMddHHmmss') AS PlanIdStr,
            CASE WHEN @now BETWEEN q.FirstStart AND q.LastEnd THEN 1 ELSE 0 END AS IsInNowWindow,
            CASE WHEN q.FirstStart > @now THEN 1 ELSE 0 END AS IsFutureSlot
        FROM #MateQuotaCallerResult q
        WHERE @palOrderCode <> N''
          AND (
              UPPER(LTRIM(RTRIM(ISNULL(q.OrderCode, N'')))) = @palOrderCode
              OR UPPER(ISNULL(q.AllApprovedMaterials, N'')) LIKE N'%' + @palOrderCode + N'%'
              OR (
                  @palGrade <> N'' AND @palColor <> N''
                  AND UPPER(LTRIM(RTRIM(ISNULL(q.Grade, N'')))) = @palGrade
                  AND UPPER(LTRIM(RTRIM(ISNULL(q.Color, N'')))) = @palColor
              )
          )
    )
    SELECT TOP 1
        'OK' AS aaa,
        m.PlanIdStr AS id,
        m.PlanIdStr AS ID_Plan,
        @mcClean AS mc,
        ISNULL(m.MoldCode, N'') AS part_die_no,
        ISNULL(m.PartNo, N'') AS part_no,
        ISNULL(CONVERT(varchar(5), m.FirstStart, 108), '08:00') AS start_time,
        ISNULL(CONVERT(varchar(5), m.LastEnd, 108), '08:00') AS end_time,
        ISNULL(m.TotalPlannedPcs, 0) AS QtyBySlot,
        CAST(ISNULL(m.IssuedTodayKg, 0) + ISNULL(sup.PendingQty, 0) AS FLOAT) AS QtyOuted,
        ISNULL(NULLIF(m.OrderCode, N''), @palOrderCode) AS order_code,
        @palDim AS dim,
        ISNULL(NULLIF(m.Grade, N''), @palGrade) AS grade,
        ISNULL(NULLIF(m.Color, N''), @palColor) AS color_code,
        CAST(CEILING(ISNULL(m.MaxAllowedKg, ISNULL(m.CalculatedKg, 0))) AS INT) AS qtyNhua
    FROM Matched m
    OUTER APPLY (
        SELECT SUM(ISNULL(QtyOut, 0)) AS PendingQty
        FROM dbo.Mate_Supply_Mate_In_Store WITH (NOLOCK)
        WHERE ID_Plan = m.PlanIdStr
          AND UPPER(LTRIM(RTRIM(ISNULL(Mc, '')))) = @mcClean
          AND ISNULL(isOut, 0) = 0
    ) sup
    ORDER BY
        CASE WHEN @supply = 0 THEN ISNULL(m.IsRunningOnMachineNow, 0) ELSE 0 END DESC,
        CASE WHEN @supply = 0 THEN m.IsInNowWindow ELSE m.IsFutureSlot END DESC,
        m.FirstStart ASC,
        m.CalculatedKg DESC;
END
GO

CREATE OR ALTER PROCEDURE [dbo].[Mate_Check_Mch_Supply_Material_Nhua_Cu]
    @mc varchar(100),
    @supply int,
    @planDate date = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @mcClean NVARCHAR(100) = UPPER(LTRIM(RTRIM(ISNULL(@mc, ''))));
    IF @mcClean LIKE N'MAY[_-]%' SET @mcClean = SUBSTRING(@mcClean, 5, 100);
    ELSE IF @mcClean LIKE N'MCH[_-]%' SET @mcClean = SUBSTRING(@mcClean, 5, 100);
    IF LEN(@mcClean) = 2 AND SUBSTRING(@mcClean, 2, 1) LIKE N'[0-9]'
        SET @mcClean = LEFT(@mcClean, 1) + N'0' + RIGHT(@mcClean, 1);

    DECLARE @heSo FLOAT = 0.25;
    DECLARE @now DATETIME = GETDATE();
    DECLARE @effDate DATE = ISNULL(@planDate,
        CASE WHEN CAST(@now AS TIME) < '08:00:00'
             THEN DATEADD(DAY, -1, CAST(@now AS DATE))
             ELSE CAST(@now AS DATE)
        END);

    IF @planDate IS NULL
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

    IF OBJECT_ID('tempdb..#MateQuotaCallerResult') IS NOT NULL DROP TABLE #MateQuotaCallerResult;
    CREATE TABLE #MateQuotaCallerResult (
        PlanDate              DATE,
        MachineCode           NVARCHAR(50),
        PartNo                NVARCHAR(100),
        MoldCode              NVARCHAR(100),
        Grade                 NVARCHAR(100),
        Color                 NVARCHAR(100),
        OrderCode             NVARCHAR(100),
        AllApprovedMaterials  NVARCHAR(MAX),
        IsRunningOnMachineNow BIT,
        FirstStart            DATETIME,
        LastEnd               DATETIME,
        TotalPlannedPcs       INT,
        CalculatedKg          DECIMAL(12, 2),
        MaxAllowedKg          DECIMAL(12, 2),
        IssuedTodayKg         DECIMAL(12, 2)
    );

    EXEC dbo.Mate_Calc_Daily_Part_Resin_Quota @Ngay = @effDate, @May = @mcClean;

    DELETE FROM #MateQuotaCallerResult
    WHERE NULLIF(LTRIM(RTRIM(ISNULL(PartNo, N''))), N'') IS NULL
       OR ISNULL(CalculatedKg, 0) <= 0;

    IF NOT EXISTS (SELECT 1 FROM #MateQuotaCallerResult)
    BEGIN
        SELECT 'EMPTY' AS a;
        RETURN;
    END;

    ;WITH Ranked AS (
        SELECT
            q.*,
            FORMAT(ISNULL(q.FirstStart, CAST(q.PlanDate AS DATETIME)), 'yyyyMMddHHmmss') AS PlanIdStr,
            CASE WHEN @now BETWEEN q.FirstStart AND q.LastEnd THEN 1 ELSE 0 END AS IsInNowWindow,
            CASE WHEN q.FirstStart > @now THEN 1 ELSE 0 END AS IsFutureSlot
        FROM #MateQuotaCallerResult q
    )
    SELECT TOP 1
        'OK' AS aaa,
        r.PlanIdStr AS id,
        r.PlanIdStr AS ID_Plan,
        @mcClean AS mc,
        ISNULL(r.MoldCode, N'') AS part_die_no,
        ISNULL(r.PartNo, N'') AS part_no,
        ISNULL(CONVERT(varchar(5), r.FirstStart, 108), '08:00') AS start_time,
        ISNULL(CONVERT(varchar(5), r.LastEnd, 108), '08:00') AS end_time,
        ISNULL(r.TotalPlannedPcs, 0) AS QtyBySlot,
        CAST(ISNULL(r.IssuedTodayKg, 0) + ISNULL(sup.PendingAll, 0) AS FLOAT) AS QtyOuted,
        CAST(ISNULL(sup.PendingOld, 0) AS FLOAT) AS QtyOutOlded,
        ISNULL(r.OrderCode, N'') AS order_code,
        '' AS dim,
        ISNULL(r.Grade, N'') AS grade,
        ISNULL(r.Color, N'') AS color_code,
        CAST(CEILING(ISNULL(r.MaxAllowedKg, ISNULL(r.CalculatedKg, 0)) * @heSo) AS INT) AS qtyNhua
    FROM Ranked r
    OUTER APPLY (
        SELECT
            SUM(ISNULL(QtyOut, 0)) AS PendingAll,
            SUM(CASE WHEN Typee = 'REGRIND' THEN ISNULL(QtyOut, 0) ELSE 0 END) AS PendingOld
        FROM dbo.Mate_Supply_Mate_In_Store WITH (NOLOCK)
        WHERE ID_Plan = r.PlanIdStr
          AND UPPER(LTRIM(RTRIM(ISNULL(Mc, '')))) = @mcClean
          AND ISNULL(isOut, 0) = 0
    ) sup
    ORDER BY
        CASE WHEN @supply = 0 THEN ISNULL(r.IsRunningOnMachineNow, 0) ELSE 0 END DESC,
        CASE WHEN @supply = 0 THEN r.IsInNowWindow ELSE r.IsFutureSlot END DESC,
        r.FirstStart ASC,
        r.CalculatedKg DESC;
END
GO
-- Auto-strip MAY_/MCH_ in Mate_CheckMchOut
CREATE OR ALTER PROCEDURE [dbo].[Mate_CheckMchOut]
    @ID varchar(100),
    @Machine varchar(20),
    @Type_Out varchar(20)
AS
BEGIN
    SET NOCOUNT ON;

    -- Chuẩn hóa mã máy: bỏ tiền tố MAY_ / MAY- / MCH_ / MCH- (VD: MAY_A01 -> A01)
    SET @Machine = UPPER(LTRIM(RTRIM(ISNULL(@Machine, ''))));
    IF @Machine LIKE 'MAY[_-]%' SET @Machine = SUBSTRING(@Machine, 5, 20);
    ELSE IF @Machine LIKE 'MCH[_-]%' SET @Machine = SUBSTRING(@Machine, 5, 20);
    IF LEN(@Machine) = 2 AND SUBSTRING(@Machine, 2, 1) LIKE '[0-9]'
        SET @Machine = LEFT(@Machine, 1) + '0' + RIGHT(@Machine, 1);

    declare @tbTemp table (MCH_Ton varchar(50), MCH_Type varchar(50), MCH varchar(50), Dry varchar(50), Tank varchar(50), Row_Name varchar(50), PartNo varchar(50), Die varchar(50))

    insert into @tbTemp (MCH_Ton, MCH_Type, MCH, Dry, Tank, Row_Name, PartNo)
    exec dbo.[Mate_Load_Machine] @Machine

    if((select count(*) from @tbTemp) = 0)
        begin
            select 'error' as res
            return
        end

    declare @PartNoChange varchar(100)
    select @PartNoChange = isnull(PartNo,'') from @tbTemp

    if(@PartNoChange <> '')
        begin
            declare @fullPartNoStr varchar(100) = @PartNoChange
            declare @dieStr varchar(100) = ''
            if(charindex('.', @PartNoChange) > 0)
                begin
                    set @fullPartNoStr = substring(@PartNoChange, 1, charindex('.', @PartNoChange) - 1)
                    set @dieStr = substring(@PartNoChange, charindex('.', @PartNoChange) + 1, len(@PartNoChange))
                end

            update @tbTemp set PartNo = @fullPartNoStr, Die = @dieStr

            declare @PartNo varchar(100), @Die varchar(100)
            select @PartNo = PartNo, @Die = Die from @tbTemp

            declare @tbTemp1 table (ID varchar(50), PartNo varchar(50), Die varchar(50), Grade varchar(50), Color varchar(50), Km_Code varchar(50), Dim varchar(50), shot_weight varchar(50), run_wei varchar(50), run_Qty varchar(50), Cavity varchar(50), total varchar(50))

            insert into @tbTemp1 (ID, PartNo, Die, Grade, Color, Km_Code, Dim, shot_weight, run_wei, run_Qty, Cavity, total)
            exec dbo.Mate_Get_Info '', '', @PartNo, ''

            declare @fullPartNo varchar(100), @Color_Code varchar(200), @Grade varchar(200), @Km_Code varchar(200)
            select top 1 @fullPartNo = PartNo, @Color_Code = LTRIM(RTRIM(Color)), @Grade = LTRIM(RTRIM(Grade)), @Km_Code = Km_Code from @tbTemp1

            select 1 as res, @Color_Code as Color_Code, @Grade as Grade,
                CASE
                    WHEN @fullPartNo is null THEN @PartNo
                    ELSE @fullPartNo
                END as PartNo
        end
    else
        begin
            select 2 as res
        end
END
GO

-- Auto-strip GIA_ prefix in warehouse location procs
CREATE OR ALTER PROCEDURE [dbo].[Mate_Up_Area_Stock]
    @Loca varchar(30),
    @id varchar(100),
    @kmCode varchar(100)
AS
BEGIN
    SET NOCOUNT ON;

    SET @Loca = UPPER(LTRIM(RTRIM(ISNULL(@Loca, ''))));
    IF @Loca LIKE 'GIA[_-]%' SET @Loca = SUBSTRING(@Loca, 5, 30);

    declare @Qty float = 0, @maxWei float = 0

    select @Qty = isnull(a.Qty,0), @maxWei = isnull(b.Max_Weight,0) from
    (select Stock.ID_Location, sum(Stock.Qty) as Qty from dbo.[Mate_Stock] as Stock with (nolock)
    where ID_Location = @Loca and Qty > 0 group by ID_Location) as a
    right join dbo.[Mate_Location] as b with (nolock) on a.ID_Location = b.Detail_Loca
    where b.Detail_Loca = @Loca

    if(@Qty < @maxWei)
        begin
            declare @fifoo int = 1
            select @fifoo = isnull([Fifoo], 1) from dbo.[Mate_Current_Fifo] with (nolock) where [Mate_Code] = @kmCode

            update dbo.[Mate_Stock] set ID_Location = @Loca, Fifo = @fifoo where ID = @id

            if(@fifoo = 1)
                begin
                    insert into dbo.[Mate_Current_Fifo] ([Mate_Code], [Fifoo]) values (@kmCode, 2)
                end
            else
                begin
                    update dbo.[Mate_Current_Fifo] set [Fifoo] = [Fifoo] + 1 where [Mate_Code] = @kmCode
                end
            select 'success' as a
        end
    else
        begin
            select 'error' as a
        end
END
GO

CREATE OR ALTER PROCEDURE [dbo].[Mate_Up_Change_Area]
    @area varchar(100),
    @IdPallet varchar(100)
AS
BEGIN
    SET NOCOUNT ON;

    SET @area = UPPER(LTRIM(RTRIM(ISNULL(@area, ''))));
    IF @area LIKE 'GIA[_-]%' SET @area = SUBSTRING(@area, 5, 100);

    declare @Area_Old varchar(50), @grade varchar(50), @color varchar(50), @KmCode varchar(50)
    select @Area_Old = ID_Location, @grade = b.Grade, @color = b.Color_Code, @KmCode = b.ID_Master_Material from dbo.[Mate_Stock] as a with (nolock)
    left join dbo.[Mate_Store_In_New] as b with (nolock) on a.ID = b.ID
    where a.ID = @IdPallet
    if(@area = 'OVER')
        begin
            insert into dbo.[Mate_His_Change_Area] ([ID_Pallet], [Area_Old], [Arear_New]) values (@IdPallet, @Area_Old, @area)
            update dbo.[Mate_Stock] set ID_Location = @area, Note = CONCAT(isnull(Note,''), '-ChangArea') where ID = @IdPallet
            select '1' as a
            return
        end
    BEGIN TRANSACTION
        begin try
            if(exists(select Loca from dbo.[Mate_Layout_Material] where KmCode = @KmCode and Loca = @area))
                begin
                    insert into dbo.[Mate_His_Change_Area] ([ID_Pallet], [Area_Old], [Arear_New]) values (@IdPallet, @Area_Old, @area)
                    update dbo.[Mate_Stock] set ID_Location = @area, Note = CONCAT(isnull(Note,''), '-ChangArea') where ID = @IdPallet
                    select '1' as a
                end
            else
                begin
                    select '3' as a
                end
            COMMIT
        end try
        begin catch
            select '2' as a
            ROLLBACK
        end catch
END
GO

CREATE OR ALTER PROCEDURE [dbo].[Mate_CheckLayoutInfo]
    @layout varchar(100)
AS
BEGIN
    SET NOCOUNT ON;

    SET @layout = UPPER(LTRIM(RTRIM(ISNULL(@layout, ''))));
    IF @layout LIKE 'GIA[_-]%' SET @layout = SUBSTRING(@layout, 5, 100);

    select b.ID, b.Grade, b.Color_Code, a.Qty, N'Nguyên' as Typee, b.Lot_No from dbo.Mate_Stock as a with (nolock)
    left join dbo.[Mate_Store_In_New] as b with (nolock) on a.ID = b.ID
    where a.ID_Location = @layout and a.Qty > 0
END
GO

-- Fix LEFT JOIN cho Mate_Reg_Proc_Get_Inform_New_Mate (tranh mat ban ghi khi ID_Type_Pallet NULL)
CREATE OR ALTER PROCEDURE [dbo].[Mate_Reg_Proc_Get_Inform_New_Mate]
AS
BEGIN
    SET NOCOUNT ON;
    SELECT TOP 1
        a.[ID_Master_Material],
        a.[Grade],
        a.[Color_Code],
        a.[Lot_No],
        a.[ID],
        a.[Dim],
        ISNULL(c.Weightt, 20.0) AS Weightt
    FROM dbo.[Mate_Store_In_New] AS a WITH (NOLOCK)
    LEFT JOIN dbo.[Mate_Master_Inform] AS b WITH (NOLOCK)
        ON a.ID_Master_Material = b.KM_Code AND ISNULL(a.Dim, '') = ISNULL(b.Dim, '')
    LEFT JOIN dbo.Mate_Master_Pallet AS c WITH (NOLOCK)
        ON b.ID_Type_Pallet = c.ID
    WHERE a.isStoreIn = 0
    ORDER BY a.sDate DESC;
END
GO


-- Seed cấu hình PC trạm cân TS-MOLD-JPC058 (đổi IP_PLC / TypeGate theo thực tế nếu cần)
IF NOT EXISTS (SELECT 1 FROM dbo.Mate_A_Gate_PC WHERE NamePC = 'TS-MOLD-JPC058')
BEGIN
    INSERT INTO dbo.Mate_A_Gate_PC (NamePC, TypeGate, Cam, SaveImage, IP_PLC, Port_PLC)
    VALUES ('TS-MOLD-JPC058', 'ALL', 0, '', '127.0.0.1', '503');
END
GO
