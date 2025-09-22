ALTER PROCEDURE [gdpr].[GetColumns]
    @SchemaName SYSNAME,
    @TableName SYSNAME,
    @KeyColumn SYSNAME,
    @ExampleKeyColumnId sql_variant = NULL  -- optional example key to get column values
AS
BEGIN
    SET NOCOUNT ON;

    -- Validate table existence
    DECLARE @KeyTableId INT = OBJECT_ID(QUOTENAME(@SchemaName) + '.' + QUOTENAME(@TableName));
    IF @KeyTableId IS NULL
    BEGIN
        RAISERROR('Table %s.%s does not exist.', 16, 1, @SchemaName, @TableName);
        RETURN;
    END;

    -- Validate key column existence and get its type info
    DECLARE @KeyColumnId INT,
            @KeyColumnType SYSNAME,
            @KeyColumnUserTypeId INT;
    SELECT 
        @KeyColumnId = column_id,
        @KeyColumnType = ty.name,
        @KeyColumnUserTypeId = c.user_type_id
    FROM sys.columns c
    INNER JOIN sys.types ty ON c.user_type_id = ty.user_type_id
    WHERE c.object_id = @KeyTableId AND c.name = @KeyColumn;

    IF @KeyColumnId IS NULL
    BEGIN
        RAISERROR('Column %s does not exist in table %s.%s.', 16, 1, @KeyColumn, @SchemaName, @TableName);
        RETURN;
    END;

    -- Drop temp tables if they exist
    IF OBJECT_ID('tempdb..#Columns') IS NOT NULL DROP TABLE #Columns;
    IF OBJECT_ID('tempdb..#Inbound') IS NOT NULL DROP TABLE #Inbound;
    IF OBJECT_ID('tempdb..#Outbound') IS NOT NULL DROP TABLE #Outbound;
    IF OBJECT_ID('tempdb..#Manual') IS NOT NULL DROP TABLE #Manual;

    -- Inbound FKs referencing key table column (store the FK column name)
    SELECT 
        fk.parent_object_id AS TableObjectId,
        fkc.parent_column_id AS FKColumnId,
        CAST(NULL AS INT) AS ThisFKColumnInKeyTable,
        pc.name AS FKColumnName  -- Store the actual FK column name
    INTO #Inbound
    FROM sys.foreign_keys fk
    INNER JOIN sys.foreign_key_columns fkc ON fk.object_id = fkc.constraint_object_id
    INNER JOIN sys.columns pc ON fkc.parent_object_id = pc.object_id AND fkc.parent_column_id = pc.column_id
    WHERE fkc.referenced_object_id = @KeyTableId AND fkc.referenced_column_id = @KeyColumnId;

    -- Outbound FKs from key table to others (store the referenced column name)
    SELECT 
        fk.referenced_object_id AS TableObjectId,
        fkc.referenced_column_id AS FKColumnId,
        fkc.parent_column_id AS ThisFKColumnInKeyTable,
        rc.name AS ReferencedColumnName,  -- Store the referenced column name
        pc.name AS FKColumnName           -- Store the FK column name in key table
    INTO #Outbound
    FROM sys.foreign_keys fk
    INNER JOIN sys.foreign_key_columns fkc ON fk.object_id = fkc.constraint_object_id
    INNER JOIN sys.columns rc ON fkc.referenced_object_id = rc.object_id AND fkc.referenced_column_id = rc.column_id
    INNER JOIN sys.columns pc ON fkc.parent_object_id = pc.object_id AND fkc.parent_column_id = pc.column_id
    WHERE fk.parent_object_id = @KeyTableId;

    -- Manual related tables from convention function
    -- Find tables that have their own lookup functions (fn[TableName]RecordsLookup)
    -- Look for functions in the gdpr schema since that's where GDPR functions are located
    SELECT 
        t.object_id AS TableObjectId,
        CAST(NULL AS INT) AS FKColumnId,
        CAST(NULL AS INT) AS ThisFKColumnInKeyTable,
        CAST(NULL AS SYSNAME) AS FKColumnName,
        o.name AS FunctionName  -- Store the function name
    INTO #Manual
    FROM sys.objects o
    INNER JOIN sys.tables t ON LOWER(t.name) = LOWER(SUBSTRING(o.name, 3, LEN(o.name) - 2 - LEN('RecordsLookup')))
    WHERE o.type IN ('TF', 'IF')
      AND SCHEMA_NAME(o.schema_id) = 'gdpr'  -- Look specifically in gdpr schema for lookup functions
      AND o.name LIKE 'fn%RecordsLookup'
      AND t.object_id != @KeyTableId;  -- Exclude the key table itself

    -- Create temp table #Columns with metadata and placeholder for values
    CREATE TABLE #Columns (
        SchemaName SYSNAME,
        TableName SYSNAME,
        ColumnName SYSNAME,
        ColumnType NVARCHAR(128),
        IsForeignKeyToKeyColumn BIT,
        RelationType NVARCHAR(20),
        ColumnValue SQL_VARIANT NULL,
        WhereColumnName SYSNAME NULL,  -- Store which column to use in WHERE clause
        AnonymisationGroup NVARCHAR(255) NULL,  -- Store anonymisation group information
        AddExtendedPropertyCommand NVARCHAR(MAX) NULL  -- Store the sp_addextendedproperty command
    );

    -- Insert Inbound relationships
    INSERT INTO #Columns (SchemaName, TableName, ColumnName, ColumnType, IsForeignKeyToKeyColumn, RelationType, ColumnValue, WhereColumnName, AnonymisationGroup, AddExtendedPropertyCommand)
    SELECT 
        s.name,
        t.name,
        c.name,
        ty.name + 
            CASE 
                WHEN ty.name IN ('nvarchar', 'varchar', 'char', 'nchar') THEN
                    '(' + CASE WHEN c.max_length = -1 THEN 'max' ELSE CAST(c.max_length / CASE WHEN ty.name IN ('nvarchar','nchar') THEN 2 ELSE 1 END AS VARCHAR(10)) END + ')'
                WHEN ty.name IN ('decimal', 'numeric') THEN
                    '(' + CAST(c.precision AS VARCHAR(10)) + ',' + CAST(c.scale AS VARCHAR(10)) + ')'
                ELSE ''
            END,
        CASE WHEN i.FKColumnId IS NOT NULL AND i.FKColumnId = c.column_id THEN 1 ELSE 0 END,
        'Inbound',
        CAST(NULL AS sql_variant),
        i.FKColumnName,  -- Use the actual FK column name for WHERE clause
        CAST(NULL AS NVARCHAR(255)),  -- Initialize AnonymisationGroup as NULL
        CAST(NULL AS NVARCHAR(MAX))   -- Initialize AddExtendedPropertyCommand as NULL
    FROM #Inbound i
    INNER JOIN sys.tables t ON t.object_id = i.TableObjectId
    INNER JOIN sys.schemas s ON s.schema_id = t.schema_id
    INNER JOIN sys.columns c ON c.object_id = t.object_id
    INNER JOIN sys.types ty ON c.user_type_id = ty.user_type_id;

    -- Insert Outbound relationships
    INSERT INTO #Columns (SchemaName, TableName, ColumnName, ColumnType, IsForeignKeyToKeyColumn, RelationType, ColumnValue, WhereColumnName, AnonymisationGroup, AddExtendedPropertyCommand)
    SELECT 
        s.name,
        t.name,
        c.name,
        ty.name + 
            CASE 
                WHEN ty.name IN ('nvarchar', 'varchar', 'char', 'nchar') THEN
                    '(' + CASE WHEN c.max_length = -1 THEN 'max' ELSE CAST(c.max_length / CASE WHEN ty.name IN ('nvarchar','nchar') THEN 2 ELSE 1 END AS VARCHAR(10)) END + ')'
                WHEN ty.name IN ('decimal', 'numeric') THEN
                    '(' + CAST(c.precision AS VARCHAR(10)) + ',' + CAST(c.scale AS VARCHAR(10)) + ')'
                ELSE ''
            END,
        CASE WHEN t.object_id = @KeyTableId AND o.ThisFKColumnInKeyTable = c.column_id THEN 1 ELSE 0 END,
        'Outbound',
        CAST(NULL AS sql_variant),
        o.ReferencedColumnName + '|' + o.FKColumnName,  -- Store both referenced column and FK column names separated by |
        CAST(NULL AS NVARCHAR(255)),  -- Initialize AnonymisationGroup as NULL
        CAST(NULL AS NVARCHAR(MAX))   -- Initialize AddExtendedPropertyCommand as NULL
    FROM #Outbound o
    INNER JOIN sys.tables t ON t.object_id = o.TableObjectId
    INNER JOIN sys.schemas s ON s.schema_id = t.schema_id
    INNER JOIN sys.columns c ON c.object_id = t.object_id
    INNER JOIN sys.types ty ON c.user_type_id = ty.user_type_id;

    -- Insert Manual relationships  
    INSERT INTO #Columns (SchemaName, TableName, ColumnName, ColumnType, IsForeignKeyToKeyColumn, RelationType, ColumnValue, WhereColumnName, AnonymisationGroup, AddExtendedPropertyCommand)
    SELECT 
        s.name,
        t.name,
        c.name,
        ty.name + 
            CASE 
                WHEN ty.name IN ('nvarchar', 'varchar', 'char', 'nchar') THEN
                    '(' + CASE WHEN c.max_length = -1 THEN 'max' ELSE CAST(c.max_length / CASE WHEN ty.name IN ('nvarchar','nchar') THEN 2 ELSE 1 END AS VARCHAR(10)) END + ')'
                WHEN ty.name IN ('decimal', 'numeric') THEN
                    '(' + CAST(c.precision AS VARCHAR(10)) + ',' + CAST(c.scale AS VARCHAR(10)) + ')'
                ELSE ''
            END,
        0,
        'Manual',
        CAST(NULL AS sql_variant),
        m.FunctionName,  -- Store the function name in WhereColumnName field for manual relationships
        CAST(NULL AS NVARCHAR(255)),  -- Initialize AnonymisationGroup as NULL
        CAST(NULL AS NVARCHAR(MAX))   -- Initialize AddExtendedPropertyCommand as NULL
    FROM #Manual m
    INNER JOIN sys.tables t ON t.object_id = m.TableObjectId
    INNER JOIN sys.schemas s ON s.schema_id = t.schema_id
    INNER JOIN sys.columns c ON c.object_id = t.object_id
    INNER JOIN sys.types ty ON c.user_type_id = ty.user_type_id;

    -- Insert KeyTable relationship
    INSERT INTO #Columns (SchemaName, TableName, ColumnName, ColumnType, IsForeignKeyToKeyColumn, RelationType, ColumnValue, WhereColumnName, AnonymisationGroup, AddExtendedPropertyCommand)
    SELECT 
        s.name,
        t.name,
        c.name,
        ty.name + 
            CASE 
                WHEN ty.name IN ('nvarchar', 'varchar', 'char', 'nchar') THEN
                    '(' + CASE WHEN c.max_length = -1 THEN 'max' ELSE CAST(c.max_length / CASE WHEN ty.name IN ('nvarchar','nchar') THEN 2 ELSE 1 END AS VARCHAR(10)) END + ')'
                WHEN ty.name IN ('decimal', 'numeric') THEN
                    '(' + CAST(c.precision AS VARCHAR(10)) + ',' + CAST(c.scale AS VARCHAR(10)) + ')'
                ELSE ''
            END,
        0,
        'KeyTable',
        CAST(NULL AS sql_variant),
        @KeyColumn,  -- Use the actual key column for WHERE clause
        CAST(NULL AS NVARCHAR(255)),  -- Initialize AnonymisationGroup as NULL
        CAST(NULL AS NVARCHAR(MAX))   -- Initialize AddExtendedPropertyCommand as NULL
    FROM sys.tables t
    INNER JOIN sys.schemas s ON s.schema_id = t.schema_id
    INNER JOIN sys.columns c ON c.object_id = t.object_id
    INNER JOIN sys.types ty ON c.user_type_id = ty.user_type_id
    WHERE t.object_id = @KeyTableId;

    -- Update AnonymisationGroup based on extended properties
    -- Find columns that have 'anonymisationGroup' extended property and match current key
    DECLARE @CurrentKeyReference NVARCHAR(255) = @SchemaName + '.' + @TableName + '.' + @KeyColumn;
    
    UPDATE c
    SET AnonymisationGroup = CAST(ep.value AS NVARCHAR(255))
    FROM #Columns c
    INNER JOIN sys.tables t ON t.name = c.TableName AND SCHEMA_NAME(t.schema_id) = c.SchemaName
    INNER JOIN sys.columns col ON col.object_id = t.object_id AND col.name = c.ColumnName
    INNER JOIN sys.extended_properties ep ON ep.major_id = t.object_id 
                                          AND ep.minor_id = col.column_id 
                                          AND ep.name = 'anonymisationGroup'
                                          AND CAST(ep.value AS NVARCHAR(255)) = @CurrentKeyReference;

    -- Populate AddExtendedPropertyCommand for entries without AnonymisationGroup
    UPDATE #Columns
    SET AddExtendedPropertyCommand = 
        'EXEC sp_addextendedproperty ''anonymisationGroup'', ''' + 
        @CurrentKeyReference + 
        ''', ''Schema'', ''' + SchemaName + 
        ''', ''Table'', ''' + TableName + 
        ''', ''Column'', ''' + ColumnName + ''';'
    WHERE AnonymisationGroup IS NULL;

    IF @ExampleKeyColumnId IS NOT NULL
    BEGIN
        -- For each distinct table to populate values
        DECLARE @curSchema SYSNAME, @curTable SYSNAME, @curRelationType NVARCHAR(20);

        DECLARE cur CURSOR LOCAL FAST_FORWARD FOR
        SELECT DISTINCT SchemaName, TableName, RelationType FROM #Columns;

        OPEN cur;
        FETCH NEXT FROM cur INTO @curSchema, @curTable, @curRelationType;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            IF @curRelationType = 'Manual'
            BEGIN
                -- Handle manual relationships using the stored function name
                DECLARE @functionName SYSNAME;
                SELECT TOP 1 @functionName = WhereColumnName 
                FROM #Columns 
                WHERE SchemaName = @curSchema AND TableName = @curTable AND RelationType = 'Manual';
                
                -- Update each column for manual tables
                DECLARE @colName3 SYSNAME;
                DECLARE col_cursor3 CURSOR LOCAL FAST_FORWARD FOR
                    SELECT ColumnName FROM #Columns 
                    WHERE SchemaName = @curSchema AND TableName = @curTable AND RelationType = 'Manual';

                OPEN col_cursor3;
                FETCH NEXT FROM col_cursor3 INTO @colName3;

                WHILE @@FETCH_STATUS = 0
                BEGIN
                    DECLARE @manualSql NVARCHAR(MAX) = N'
                    UPDATE #Columns
                    SET ColumnValue = (
                        SELECT TOP 1 CAST(' + QUOTENAME(@colName3) + ' AS sql_variant)
                        FROM ' + QUOTENAME(@curSchema) + '.' + QUOTENAME(@curTable) + ' mt
                        WHERE mt.Id IN (
                            SELECT Id FROM gdpr.' + QUOTENAME(@functionName) + '(CAST(@keyValue AS INT))
                        )
                    )
                    WHERE SchemaName = ''' + @curSchema + ''' AND TableName = ''' + @curTable + ''' AND ColumnName = ''' + @colName3 + ''';
                    ';
                    
                    BEGIN TRY
                        EXEC sp_executesql @manualSql,
                            N'@keyValue sql_variant',
                            @keyValue = @ExampleKeyColumnId;
                    END TRY
                    BEGIN CATCH
                        PRINT 'Error updating manual column ' + @colName3 + ': ' + ERROR_MESSAGE();
                    END CATCH

                    FETCH NEXT FROM col_cursor3 INTO @colName3;
                END

                CLOSE col_cursor3;
                DEALLOCATE col_cursor3;
            END
            ELSE
            BEGIN
                -- Handle regular FK relationships
                DECLARE @colName2 SYSNAME;
                DECLARE @sql NVARCHAR(MAX);
                DECLARE @whereCol SYSNAME;

                DECLARE col_cursor CURSOR LOCAL FAST_FORWARD FOR
                    SELECT ColumnName, WhereColumnName FROM #Columns 
                    WHERE SchemaName = @curSchema AND TableName = @curTable AND RelationType = @curRelationType;

                OPEN col_cursor;
                FETCH NEXT FROM col_cursor INTO @colName2, @whereCol;

                WHILE @@FETCH_STATUS = 0
                BEGIN
                    IF @whereCol IS NOT NULL
                    BEGIN
                        -- For outbound relationships, we need to get the FK value first
                        IF @curRelationType = 'Outbound'
                        BEGIN
                            -- Parse the WhereColumnName to get both referenced column and FK column
                            DECLARE @referencedCol SYSNAME = SUBSTRING(@whereCol, 1, CHARINDEX('|', @whereCol) - 1);
                            DECLARE @fkCol SYSNAME = SUBSTRING(@whereCol, CHARINDEX('|', @whereCol) + 1, LEN(@whereCol));
                            
                            SET @sql = N'
                            UPDATE #Columns
                            SET ColumnValue = (
                                SELECT TOP 1 CAST(' + QUOTENAME(@colName2) + ' AS sql_variant)
                                FROM ' + QUOTENAME(@curSchema) + '.' + QUOTENAME(@curTable) + '
                                WHERE ' + QUOTENAME(@referencedCol) + ' = (
                                    SELECT ' + QUOTENAME(@fkCol) + ' 
                                    FROM ' + QUOTENAME(@SchemaName) + '.' + QUOTENAME(@TableName) + '
                                    WHERE ' + QUOTENAME(@KeyColumn) + ' = @keyValue
                                )
                            )
                            WHERE SchemaName = ''' + @curSchema + ''' AND TableName = ''' + @curTable + ''' AND ColumnName = ''' + @colName2 + ''';
                            ';
                        END
                        ELSE
                        BEGIN
                            -- For inbound and key table relationships
                            SET @sql = N'
                            UPDATE #Columns
                            SET ColumnValue = (
                                SELECT TOP 1 CAST(' + QUOTENAME(@colName2) + ' AS sql_variant)
                                FROM ' + QUOTENAME(@curSchema) + '.' + QUOTENAME(@curTable) + '
                                WHERE ' + QUOTENAME(@whereCol) + ' = @keyValue
                            )
                            WHERE SchemaName = ''' + @curSchema + ''' AND TableName = ''' + @curTable + ''' AND ColumnName = ''' + @colName2 + ''';
                            ';
                        END

                        -- Execute with parameter
                        BEGIN TRY
                            EXEC sp_executesql @sql,
                                N'@keyValue sql_variant',
                                @keyValue = @ExampleKeyColumnId;
                        END TRY
                        BEGIN CATCH
                            PRINT 'Error updating column ' + @colName2 + ': ' + ERROR_MESSAGE();
                        END CATCH
                    END

                    FETCH NEXT FROM col_cursor INTO @colName2, @whereCol;
                END

                CLOSE col_cursor;
                DEALLOCATE col_cursor;
            END

            FETCH NEXT FROM cur INTO @curSchema, @curTable, @curRelationType;
        END;

        CLOSE cur;
        DEALLOCATE cur;
    END;

    -- Clean up WhereColumnName for display (remove the pipe separator for outbound relationships)
    UPDATE #Columns 
    SET WhereColumnName = CASE 
        WHEN RelationType = 'Outbound' AND CHARINDEX('|', WhereColumnName) > 0 
        THEN SUBSTRING(WhereColumnName, 1, CHARINDEX('|', WhereColumnName) - 1)
        ELSE WhereColumnName 
    END;

    -- Return final result (include the new AddExtendedPropertyCommand column after ColumnName)
    SELECT SchemaName, TableName, ColumnName, AddExtendedPropertyCommand, ColumnType, IsForeignKeyToKeyColumn, RelationType, ColumnValue, AnonymisationGroup, WhereColumnName
    FROM #Columns
    ORDER BY RelationType, SchemaName, TableName, ColumnName;

    -- Cleanup
    DROP TABLE #Columns;
    DROP TABLE #Inbound;
    DROP TABLE #Outbound;
    DROP TABLE #Manual;
END;
GO


