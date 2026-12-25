/* ============================================================================
   SCRIPT DB TRUNG GIAN: [Material_Remote_Ver03] TRÊN SERVER JIG
   Kiến trúc: PC Cân -> [Material_Remote_Ver03] ==Linked Server [10.16.1.61]==> [MaterialVer03]
   ============================================================================ */

SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID('dbo.Mate_Config_Gate_ComPort', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.Mate_Config_Gate_ComPort(
        ID int IDENTITY(1,1) NOT NULL,
        Gate varchar(50) NULL,
        ComPort varchar(50) NULL,
        Typee varchar(50) NULL,
        Sta bit NULL CONSTRAINT DF_Mate_Config_Gate_ComPort_Sta DEFAULT ((1)),
        CONSTRAINT PK_Mate_Config_Gate_ComPort PRIMARY KEY CLUSTERED (ID ASC)
    );
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_A_Gate_PC_Remote
    @NamePC varchar(50)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql NVARCHAR(MAX) = N'SELECT * FROM [MaterialVer03].[dbo].[Mate_A_Gate_PC] WITH (NOLOCK) WHERE NamePC = ?';
    EXEC (@sql, @NamePC) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_User_Gate_Material_Remote
    @system varchar(20) = ''
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql NVARCHAR(MAX) = N'EXEC [MaterialVer03].[dbo].[Mate_User_Gate_Material] @system = ?';
    EXEC (@sql, @system) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_A_Get_Master_Bi_Remote
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql NVARCHAR(MAX) = N'EXEC [MaterialVer03].[dbo].[Mate_A_Get_Master_Bi]';
    EXEC (@sql) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_Reg_Proc_Get_Inform_New_Mate_Remote
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql NVARCHAR(MAX) = N'EXEC [MaterialVer03].[dbo].[Mate_Reg_Proc_Get_Inform_New_Mate]';
    EXEC (@sql) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_Reg_Proc_Check_Inform_Qr_Bag_Remote
    @Qr varchar(100)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql NVARCHAR(MAX) = N'EXEC [MaterialVer03].[dbo].[Mate_Reg_Proc_Check_Inform_Qr_Bag] @Qr = ?';
    EXEC (@sql, @Qr) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_A_Gate_Store_In_Remote
    @ID_Km varchar(100),
    @Scale_Dim float,
    @ScaleActual float,
    @TypeBi nvarchar(200),
    @typee varchar(20)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql NVARCHAR(MAX) = N'
        EXEC [MaterialVer03].[dbo].[Mate_A_Gate_Store_In]
            @ID_Km = ?, @Scale_Dim = ?, @ScaleActual = ?, @TypeBi = ?, @typee = ?';
    EXEC (@sql, @ID_Km, @Scale_Dim, @ScaleActual, @TypeBi, @typee) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_Get_Shift_Remote
    @date varchar(50) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @d varchar(50) = ISNULL(@date, CONVERT(varchar(19), GETDATE(), 120));
    DECLARE @sql NVARCHAR(MAX) = N'EXEC [MOMSDDB].[dbo].[BC_getSHIFT] ?';
    EXEC (@sql, @d) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_Get_Material_Inform_Remote
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql NVARCHAR(MAX) = N'EXEC [MaterialVer03].[dbo].[Mate_Get_Material_Inform]';
    EXEC (@sql) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_Reg_Get_Data_Scale_Bag_Remote
    @from datetime,
    @to datetime,
    @mc varchar(10),
    @grade varchar(50),
    @color varchar(50)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql NVARCHAR(MAX) = N'
        EXEC [MaterialVer03].[dbo].[Mate_Reg_Get_Data_Scale_Bag]
            @from1 = ?, @to1 = ?, @mc = ?, @grade = ?, @color = ?';
    EXEC (@sql, @from, @to, @mc, @grade, @color) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_Reg_Store_In_Proc_Remote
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
    DECLARE @sql NVARCHAR(MAX) = N'
        EXEC [MaterialVer03].[dbo].[Mate_Reg_Store_In_Proc]
            @ID = ?, @Name = ?, @Code = ?, @Mc = ?, @Grade = ?,
            @Color = ?, @Qty = ?, @Km = ?, @Dim = ?, @locKimLoai = ?';
    EXEC (@sql, @ID, @Name, @Code, @Mc, @Grade, @Color, @Qty, @Km, @Dim, @locKimLoai) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_B_Log_Quet_The_Remote
    @name nvarchar(200),
    @com varchar(50),
    @inOut varchar(50) = 'OUT'
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql NVARCHAR(MAX) = N'
        INSERT INTO [MaterialVer03].[dbo].[Mate_B_His_Quet_The_Gate_Material] ([name], [comPort], [inOut])
        VALUES (?, ?, ?)';
    EXEC (@sql, @name, @com, @inOut) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_B_Load_Inform_Kho_Remote
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql NVARCHAR(MAX) = N'EXEC [MaterialVer03].[dbo].[Mate_B_Load_Inform_Kho]';
    EXEC (@sql) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_B_Load_Master_Tank_Remote
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql NVARCHAR(MAX) = N'EXEC [MaterialVer03].[dbo].[Mate_B_Load_Master_Tank]';
    EXEC (@sql) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_B_Tank_Nhap_Kho_Remote
    @Tank varchar(50),
    @Scale varchar(50),
    @code nvarchar(50)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql NVARCHAR(MAX) = N'
        EXEC [MaterialVer03].[dbo].[Mate_B_Tank_Nhap_Kho]
            @Tank = ?, @Scale = ?, @code = ?';
    EXEC (@sql, @Tank, @Scale, @code) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_B_Load_Tank_Inform_Remote
    @Tank varchar(50),
    @typee varchar(20) = 'TRONG'
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql NVARCHAR(MAX) = N'
        EXEC [MaterialVer03].[dbo].[Mate_B_Load_Tank_Inform]
            @Tank = ?, @typee = ?';
    EXEC (@sql, @Tank, @typee) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_B_Tank_Out_Kho_Remote
    @Tank varchar(50),
    @name nvarchar(50),
    @scale varchar(50),
    @weightOut float
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql NVARCHAR(MAX) = N'
        EXEC [MaterialVer03].[dbo].[Mate_B_Tank_Out_Kho]
            @Tank = ?, @name = ?, @scale = ?, @weightOut = ?';
    EXEC (@sql, @Tank, @name, @scale, @weightOut) AT [10.16.1.61];
END
GO

CREATE OR ALTER PROCEDURE dbo.Mate_Check_Nhan_Nhua_Voi_Plan_View_Remote
    @planDate DATE
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @x DATETIME = CAST(DATEADD(DAY, 1, @planDate) AS DATETIME);
    EXEC (N'EXEC [MaterialVer03].[dbo].[Mate_Check_Nhan_Nhua_Voi_Plan_View] @x = ?', @x) AT [10.16.1.61];
END
GO


-- Seed cổng COM cho máy trạm cân TS-MOLD-JPC058 (đổi COM9/COM10 theo Device Manager thực tế nếu khác)
IF NOT EXISTS (SELECT 1 FROM dbo.Mate_Config_Gate_ComPort WHERE Gate = 'TS-MOLD-JPC058' AND Typee = 'SCALE')
BEGIN
    INSERT INTO dbo.Mate_Config_Gate_ComPort (Gate, ComPort, Typee, Sta)
    VALUES ('TS-MOLD-JPC058', 'COM9', 'SCALE', 1);
END
IF NOT EXISTS (SELECT 1 FROM dbo.Mate_Config_Gate_ComPort WHERE Gate = 'TS-MOLD-JPC058' AND Typee = 'CART')
BEGIN
    INSERT INTO dbo.Mate_Config_Gate_ComPort (Gate, ComPort, Typee, Sta)
    VALUES ('TS-MOLD-JPC058', 'COM10', 'CART', 1);
END
GO
