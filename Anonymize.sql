ALTER PROCEDURE [gdpr].[Anonymize]
    @SchemaName SYSNAME,
    @TableName SYSNAME,
    @KeyColumn SYSNAME,
    @BatchSize INT = 100,               -- Number of key IDs to process per batch
    @ExecuteImmediately BIT = 1,        -- 1 = Execute, 0 = Generate SQL only
    @GeneratedSQL NVARCHAR(MAX) = NULL OUTPUT  -- Returns the generated SQL for last batch
AS
BEGIN
    SET NOCOUNT ON;
    
    DECLARE @totalIds INT = 0;
    DECLARE @processedIds INT = 0;
    DECLARE @currentBatch INT = 1;
    DECLARE @totalBatches INT = 0;
    DECLARE @batchStart INT = 1;
    DECLARE @batchEnd INT = 0;
    DECLARE @sql NVARCHAR(MAX) = '';
    DECLARE @customUpdateSQL NVARCHAR(MAX) = '';
    DECLARE @startTime DATETIME2 = GETDATE();
    DECLARE @batchStartTime DATETIME2;
    DECLARE @anonymisationGroup NVARCHAR(255);
    DECLARE @viewName SYSNAME;
    
    -- Build anonymisation group reference
    SET @anonymisationGroup = @SchemaName + '.' + @TableName + '.' + @KeyColumn;
    
    -- Build view name based on naming convention
    SET @viewName = REPLACE(REPLACE(@anonymisationGroup, '.', ''), ' ', '') + 'ToAnonymize';
    
    PRINT '=== GDPR ANONYMIZATION STARTING (Extended with Custom Updates) ===';
    PRINT 'Anonymisation Group: ' + @anonymisationGroup;
    PRINT 'Expected View Name: gdpr.' + @viewName;
    PRINT 'Execute mode: ' + CASE WHEN @ExecuteImmediately = 1 THEN 'LIVE EXECUTION' ELSE 'DRY RUN' END;
    PRINT 'Start time: ' + CONVERT(NVARCHAR(19), @startTime, 120);
    PRINT '';
    
    -- Validate that the view exists
    DECLARE @viewObjectId INT = OBJECT_ID('gdpr.' + @viewName);
    IF @viewObjectId IS NULL
    BEGIN
        PRINT 'ERROR: View gdpr.' + @viewName + ' does not exist.';
        PRINT 'Please create this view to return the ' + @KeyColumn + ' values that should be anonymized.';
        RETURN;
    END;
    
    -- Create temp table to hold all IDs to anonymize
    CREATE TABLE #AllIdsToAnonymize (
        RowNum INT IDENTITY(1,1) PRIMARY KEY,
        KeyId INT NOT NULL UNIQUE
    );
    
    -- Create temp table for current batch
    CREATE TABLE #CurrentBatch (
        KeyId INT PRIMARY KEY
    );
    
    -- Populate temp table from view
    DECLARE @viewSQL NVARCHAR(MAX) = 'INSERT INTO #AllIdsToAnonymize (KeyId) 
                                     SELECT DISTINCT ' + QUOTENAME(@KeyColumn) + ' 
                                     FROM gdpr.' + QUOTENAME(@viewName) + ' 
                                     ORDER BY ' + QUOTENAME(@KeyColumn);
    
    BEGIN TRY
        EXEC sp_executesql @viewSQL;
        SELECT @totalIds = COUNT(*) FROM #AllIdsToAnonymize;
    END TRY
    BEGIN CATCH
        DECLARE @errorMsg NVARCHAR(500) = 'Error reading from view gdpr.' + @viewName + ': ' + ERROR_MESSAGE();
        PRINT @errorMsg;
        IF OBJECT_ID('tempdb..#AllIdsToAnonymize') IS NOT NULL DROP TABLE #AllIdsToAnonymize;
        IF OBJECT_ID('tempdb..#CurrentBatch') IS NOT NULL DROP TABLE #CurrentBatch;
        RETURN;
    END CATCH;
    
    -- Validate batch size
    IF @BatchSize < 1 SET @BatchSize = 100;
    
    IF @totalIds = 0
    BEGIN
        PRINT 'No IDs found for anonymization in view gdpr.' + @viewName;
        IF OBJECT_ID('tempdb..#AllIdsToAnonymize') IS NOT NULL DROP TABLE #AllIdsToAnonymize;
        IF OBJECT_ID('tempdb..#CurrentBatch') IS NOT NULL DROP TABLE #CurrentBatch;
        RETURN;
    END;
    
    -- Calculate total batches
    SET @totalBatches = CEILING(CAST(@totalIds AS FLOAT) / @BatchSize);
    
    PRINT 'Total IDs to process: ' + CAST(@totalIds AS NVARCHAR(10));
    PRINT 'Batch size: ' + CAST(@BatchSize AS NVARCHAR(10));
    PRINT 'Total batches: ' + CAST(@totalBatches AS NVARCHAR(10));
    
    -- Discover custom update functions
    CREATE TABLE #CustomUpdateFunctions (
        FunctionName SYSNAME,
        TableName SYSNAME
    );
    
    INSERT INTO #CustomUpdateFunctions (FunctionName, TableName)
    SELECT 
        o.name AS FunctionName,
        SUBSTRING(o.name, 3, LEN(o.name) - 2 - LEN('Update')) AS TableName  -- Remove 'fn' prefix and 'Update' suffix
    FROM sys.objects o
    WHERE o.type = 'FN'  -- Scalar functions
      AND SCHEMA_NAME(o.schema_id) = 'gdpr'
      AND o.name LIKE 'fn%Update'
      AND o.name NOT LIKE 'fn%RecordsLookup';  -- Exclude lookup functions
    
    DECLARE @customUpdateCount INT;
    SELECT @customUpdateCount = COUNT(*) FROM #CustomUpdateFunctions;
    
    IF @customUpdateCount > 0
    BEGIN
        PRINT 'Found ' + CAST(@customUpdateCount AS NVARCHAR(10)) + ' custom update functions:';
        
        DECLARE @customFuncName SYSNAME, @customTableName SYSNAME;
        DECLARE func_cursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT FunctionName, TableName FROM #CustomUpdateFunctions;
        
        OPEN func_cursor;
        FETCH NEXT FROM func_cursor INTO @customFuncName, @customTableName;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            PRINT '  - gdpr.' + @customFuncName + ' (for table: ' + @customTableName + ')';
            FETCH NEXT FROM func_cursor INTO @customFuncName, @customTableName;
        END;
        CLOSE func_cursor;
        DEALLOCATE func_cursor;
    END
    ELSE
    BEGIN
        PRINT 'No custom update functions found (gdpr.fn[TableName]Update pattern)';
    END;
    PRINT '';
    
    -- Get columns to anonymize using gdpr.GetColumns
    CREATE TABLE #ColumnsToAnonymize (
        SchemaName SYSNAME,
        TableName SYSNAME,
        ColumnName SYSNAME,
        AddExtendedPropertyCommand NVARCHAR(MAX),
        ColumnType NVARCHAR(128),
        IsForeignKeyToKeyColumn BIT,
        RelationType NVARCHAR(20),
        ColumnValue SQL_VARIANT NULL,
        AnonymisationGroup NVARCHAR(255),
        WhereColumnName SYSNAME,
        IsNullable BIT DEFAULT 0
    );
    
    INSERT INTO #ColumnsToAnonymize (SchemaName, TableName, ColumnName, AddExtendedPropertyCommand, ColumnType, IsForeignKeyToKeyColumn, RelationType, ColumnValue, AnonymisationGroup, WhereColumnName)
    EXEC [gdpr].[GetColumns] 
        @SchemaName = @SchemaName,
        @TableName = @TableName,
        @KeyColumn = @KeyColumn,
        @ExampleKeyColumnId = NULL;
    
    -- Update nullability information
    UPDATE ca
    SET IsNullable = c.is_nullable
    FROM #ColumnsToAnonymize ca
    INNER JOIN sys.tables t ON t.name = ca.TableName 
    INNER JOIN sys.schemas s ON s.schema_id = t.schema_id AND s.name = ca.SchemaName
    INNER JOIN sys.columns c ON c.object_id = t.object_id AND c.name = ca.ColumnName;
    
    -- Filter for only columns that match our anonymisation group
    DELETE FROM #ColumnsToAnonymize 
    WHERE AnonymisationGroup != @anonymisationGroup OR AnonymisationGroup IS NULL;
    
    DECLARE @columnsToAnonymizeCount INT;
    SELECT @columnsToAnonymizeCount = COUNT(*) FROM #ColumnsToAnonymize;
    
    IF @columnsToAnonymizeCount = 0
    BEGIN
        PRINT 'No columns found with anonymisation group: ' + @anonymisationGroup;
        PRINT 'Use sp_addextendedproperty to mark columns for anonymization.';
        IF OBJECT_ID('tempdb..#AllIdsToAnonymize') IS NOT NULL DROP TABLE #AllIdsToAnonymize;
        IF OBJECT_ID('tempdb..#CurrentBatch') IS NOT NULL DROP TABLE #CurrentBatch;
        IF OBJECT_ID('tempdb..#ColumnsToAnonymize') IS NOT NULL DROP TABLE #ColumnsToAnonymize;
        IF OBJECT_ID('tempdb..#CustomUpdateFunctions') IS NOT NULL DROP TABLE #CustomUpdateFunctions;
        RETURN;
    END;
    
    PRINT 'Found ' + CAST(@columnsToAnonymizeCount AS NVARCHAR(10)) + ' columns to anonymize for group: ' + @anonymisationGroup;
    PRINT '';
    
    -- Process each batch
    WHILE @batchStart <= @totalIds
    BEGIN
        SET @batchStartTime = GETDATE();
        SET @batchEnd = @batchStart + @BatchSize - 1;
        IF @batchEnd > @totalIds SET @batchEnd = @totalIds;
        
        -- Clear and populate current batch
        TRUNCATE TABLE #CurrentBatch;
        INSERT INTO #CurrentBatch (KeyId)
        SELECT KeyId 
        FROM #AllIdsToAnonymize 
        WHERE RowNum BETWEEN @batchStart AND @batchEnd;
        
        DECLARE @currentBatchSize INT = @batchEnd - @batchStart + 1;
        
        PRINT 'Processing batch ' + CAST(@currentBatch AS NVARCHAR(10)) + '/' + CAST(@totalBatches AS NVARCHAR(10)) + 
              ' (IDs ' + CAST(@batchStart AS NVARCHAR(10)) + '-' + CAST(@batchEnd AS NVARCHAR(10)) + 
              ' of ' + CAST(@totalIds AS NVARCHAR(10)) + ' total)...';
        
        -- Generate anonymization SQL for current batch
        SET @sql = '';
        
        DECLARE @currentSchema SYSNAME, @currentTable SYSNAME, @currentColumn SYSNAME, 
                @currentType NVARCHAR(128), @currentRelationType NVARCHAR(20), 
                @currentWhereColumn SYSNAME, @currentIsNullable BIT;
        
        DECLARE col_cursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT SchemaName, TableName, ColumnName, ColumnType, RelationType, WhereColumnName, IsNullable
            FROM #ColumnsToAnonymize
            ORDER BY SchemaName, TableName, ColumnName;
        
        OPEN col_cursor;
        FETCH NEXT FROM col_cursor INTO @currentSchema, @currentTable, @currentColumn, @currentType, @currentRelationType, @currentWhereColumn, @currentIsNullable;
        
        WHILE @@FETCH_STATUS = 0
        BEGIN
            -- Build UPDATE statement for this column
            SET @sql = @sql + 'UPDATE [' + @currentSchema + '].[' + @currentTable + '] SET [' + @currentColumn + '] = ';
            
            -- Extract base data type (remove precision/scale info)
            DECLARE @baseDataType SYSNAME = CASE 
                WHEN CHARINDEX('(', @currentType) > 0 THEN LEFT(@currentType, CHARINDEX('(', @currentType) - 1)
                ELSE @currentType
            END;
            
            -- Handle different data types with improved nullable logic
IF @baseDataType IN ('varchar', 'nvarchar', 'char', 'nchar', 'text', 'ntext')
BEGIN
    -- For string columns: Use *** if there was a value, preserve NULL if it was NULL
    SET @sql = @sql + 'IIF([' + @currentColumn + '] IS NULL, NULL, ';
    SET @sql = @sql + 'IIF(CHARINDEX(''@'', [' + @currentColumn + ']) > 0, ''user***@domain.com'', ''***''))';
END
ELSE IF @baseDataType IN ('datetime', 'datetime2', 'smalldatetime', 'date', 'time')
BEGIN
    -- For datetime columns: Anonymize to year start if value exists, preserve NULL if it was NULL
    IF @baseDataType IN ('datetime', 'datetime2', 'smalldatetime')
    BEGIN
        SET @sql = @sql + 'IIF([' + @currentColumn + '] IS NULL, NULL, ';
        SET @sql = @sql + 'CONVERT(' + UPPER(@baseDataType) + ', DATEFROMPARTS(YEAR([' + @currentColumn + ']), 1, 1)))';
    END
    ELSE IF @baseDataType = 'date'
    BEGIN
        SET @sql = @sql + 'IIF([' + @currentColumn + '] IS NULL, NULL, ';
        SET @sql = @sql + 'DATEFROMPARTS(YEAR([' + @currentColumn + ']), 1, 1))';
    END
    ELSE IF @baseDataType = 'time'
    BEGIN
        SET @sql = @sql + 'IIF([' + @currentColumn + '] IS NULL, NULL, ''00:00:00'')';
    END;
END
ELSE
BEGIN
    -- For other non-string columns: Use NULL if nullable, otherwise use defaults
    IF @currentIsNullable = 1
    BEGIN
        SET @sql = @sql + 'NULL';
    END
    ELSE
    BEGIN
        SET @sql = @sql + CASE 
            WHEN @baseDataType IN ('int', 'bigint', 'smallint', 'tinyint') THEN '0'
            WHEN @baseDataType IN ('decimal', 'numeric', 'float', 'real', 'money', 'smallmoney') THEN '0.00'
            WHEN @baseDataType = 'bit' THEN '0'
            ELSE '''***'''
        END;
    END;
END;
            
            -- Add WHERE clause based on relationship type
            IF @currentRelationType = 'KeyTable'
            BEGIN
                SET @sql = @sql + ' WHERE EXISTS (SELECT 1 FROM #CurrentBatch cb WHERE cb.KeyId = [' + @currentSchema + '].[' + @currentTable + '].[' + @currentWhereColumn + '])';
            END
            ELSE IF @currentRelationType = 'Inbound'
            BEGIN
                IF @currentWhereColumn IS NOT NULL
                BEGIN
                    SET @sql = @sql + ' WHERE EXISTS (SELECT 1 FROM #CurrentBatch cb WHERE cb.KeyId = [' + @currentSchema + '].[' + @currentTable + '].[' + @currentWhereColumn + '])';
                END
                ELSE
                BEGIN
                    SET @sql = @sql + ' -- WARNING: No FK column name found for inbound relationship';
                END;
            END
            ELSE IF @currentRelationType = 'Outbound'
            BEGIN
                DECLARE @fkColumn SYSNAME;
                SELECT @fkColumn = pc.name
                FROM sys.foreign_keys fk
                INNER JOIN sys.foreign_key_columns fkc ON fk.object_id = fkc.constraint_object_id
                INNER JOIN sys.columns pc ON fkc.parent_object_id = pc.object_id AND fkc.parent_column_id = pc.column_id
                INNER JOIN sys.tables pt ON fkc.parent_object_id = pt.object_id
                INNER JOIN sys.schemas ps ON pt.schema_id = ps.schema_id
                INNER JOIN sys.tables rt ON fkc.referenced_object_id = rt.object_id
                INNER JOIN sys.schemas rs ON rt.schema_id = rs.schema_id
                WHERE ps.name = @SchemaName AND pt.name = @TableName
                  AND rs.name = @currentSchema AND rt.name = @currentTable;
                
                IF @fkColumn IS NOT NULL
                BEGIN
                    SET @sql = @sql + ' WHERE [' + @currentSchema + '].[' + @currentTable + '].[' + @currentWhereColumn + '] IN (
                        SELECT [' + @fkColumn + '] FROM [' + @SchemaName + '].[' + @TableName + '] kt 
                        WHERE EXISTS (SELECT 1 FROM #CurrentBatch cb WHERE cb.KeyId = kt.[' + @KeyColumn + '])
                    )';
                END
                ELSE
                BEGIN
                    SET @sql = @sql + ' -- WARNING: No FK column found for outbound relationship';
                END;
            END
            ELSE IF @currentRelationType = 'Manual'
            BEGIN
                DECLARE @functionName SYSNAME = @currentWhereColumn;
                SET @sql = @sql + ' WHERE [' + @currentSchema + '].[' + @currentTable + '].Id IN (
                    SELECT DISTINCT f.Id 
                    FROM #CurrentBatch cb
                    CROSS APPLY gdpr.' + @functionName + '(cb.KeyId) f
                )';
            END;
            
            SET @sql = @sql + ';' + CHAR(13) + CHAR(10);
            
            FETCH NEXT FROM col_cursor INTO @currentSchema, @currentTable, @currentColumn, @currentType, @currentRelationType, @currentWhereColumn, @currentIsNullable;
        END;
        
        CLOSE col_cursor;
        DEALLOCATE col_cursor;
        
        -- Generate custom update SQL for current batch
        SET @customUpdateSQL = '';
        
        IF @customUpdateCount > 0
        BEGIN
            PRINT '  Generating custom update statements...';
            
            DECLARE @currentKeyValue SQL_VARIANT;
            DECLARE key_cursor CURSOR LOCAL FAST_FORWARD FOR
                SELECT KeyId FROM #CurrentBatch ORDER BY KeyId;
            
            OPEN key_cursor;
            FETCH NEXT FROM key_cursor INTO @currentKeyValue;
            
            WHILE @@FETCH_STATUS = 0
            BEGIN
                -- Call each custom update function for this key value
                DECLARE @currentCustomFuncName SYSNAME;
                DECLARE custom_func_cursor CURSOR LOCAL FAST_FORWARD FOR
                    SELECT FunctionName FROM #CustomUpdateFunctions;
                
                OPEN custom_func_cursor;
                FETCH NEXT FROM custom_func_cursor INTO @currentCustomFuncName;
                
                WHILE @@FETCH_STATUS = 0
                BEGIN
                    DECLARE @customSQL NVARCHAR(MAX);
                    DECLARE @functionCallSQL NVARCHAR(MAX) = 'SELECT @result = gdpr.' + QUOTENAME(@currentCustomFuncName) + '(@keyValue)';
                    
                    BEGIN TRY
                        EXEC sp_executesql @functionCallSQL, 
                            N'@keyValue sql_variant, @result NVARCHAR(MAX) OUTPUT', 
                            @keyValue = @currentKeyValue, 
                            @result = @customSQL OUTPUT;
                        
                        IF @customSQL IS NOT NULL AND @customSQL != ''
                        BEGIN
                            SET @customUpdateSQL = @customUpdateSQL + @customSQL + ';' + CHAR(13) + CHAR(10);
                        END;
                    END TRY
                    BEGIN CATCH
                        PRINT '    WARNING: Error calling custom function ' + @currentCustomFuncName + ' for ' + @KeyColumn + ' ' + CAST(@currentKeyValue AS NVARCHAR(50)) + ': ' + ERROR_MESSAGE();
                    END CATCH;
                    
                    FETCH NEXT FROM custom_func_cursor INTO @currentCustomFuncName;
                END;
                
                CLOSE custom_func_cursor;
                DEALLOCATE custom_func_cursor;
                
                FETCH NEXT FROM key_cursor INTO @currentKeyValue;
            END;
            
            CLOSE key_cursor;
            DEALLOCATE key_cursor;
        END;
        
        -- Combine anonymization SQL and custom update SQL
        SET @sql = @sql + @customUpdateSQL;
        
        -- Execute batch if requested
        IF @sql = '' OR @sql IS NULL
        BEGIN
            PRINT '  No SQL generated for this batch';
        END
        ELSE
        BEGIN
            IF @ExecuteImmediately = 1
            BEGIN
                BEGIN TRANSACTION;
                
                BEGIN TRY
                    EXEC sp_executesql @sql;
                    COMMIT TRANSACTION;
                    
                    DECLARE @batchDurationMs INT = DATEDIFF(MILLISECOND, @batchStartTime, GETDATE());
                    SET @processedIds = @processedIds + @currentBatchSize;
                    
                    DECLARE @progressMsg NVARCHAR(500);
                    DECLARE @progressPct DECIMAL(5,1) = ROUND((@processedIds * 100.0) / @totalIds, 1);
                    
                    SET @progressMsg = 'Batch ' + CAST(@currentBatch AS NVARCHAR(10)) + ' completed in ' + 
                                      CAST(@batchDurationMs AS NVARCHAR(10)) + 'ms. Progress: ' + 
                                      CAST(@processedIds AS NVARCHAR(10)) + '/' + CAST(@totalIds AS NVARCHAR(10)) + 
                                      ' (' + CAST(@progressPct AS NVARCHAR(10)) + '%)';
                    
                    PRINT @progressMsg;
                    
                END TRY
                BEGIN CATCH
                    IF @@TRANCOUNT > 0
                        ROLLBACK TRANSACTION;
                    
                    DECLARE @errorMessage NVARCHAR(1000) = ERROR_MESSAGE();
                    PRINT 'ERROR in batch ' + CAST(@currentBatch AS NVARCHAR(10)) + ': ' + @errorMessage;
                    PRINT 'Aborting anonymization due to error.';
                    
                    IF OBJECT_ID('tempdb..#AllIdsToAnonymize') IS NOT NULL DROP TABLE #AllIdsToAnonymize;
                    IF OBJECT_ID('tempdb..#CurrentBatch') IS NOT NULL DROP TABLE #CurrentBatch;
                    IF OBJECT_ID('tempdb..#ColumnsToAnonymize') IS NOT NULL DROP TABLE #ColumnsToAnonymize;
                    IF OBJECT_ID('tempdb..#CustomUpdateFunctions') IS NOT NULL DROP TABLE #CustomUpdateFunctions;
                    RETURN;
                END CATCH;
            END
            ELSE
            BEGIN
                PRINT '  Generated SQL for batch ' + CAST(@currentBatch AS NVARCHAR(10)) + ' (DRY RUN)';
            END;
        END;
        
        -- Move to next batch
        SET @batchStart = @batchEnd + 1;
        SET @currentBatch = @currentBatch + 1;
    END;
    
    -- Set output parameter to last batch SQL
    SET @GeneratedSQL = @sql;
    
    -- Final summary
    DECLARE @totalDurationSec INT = DATEDIFF(SECOND, @startTime, GETDATE());
    PRINT '';
    PRINT '=== GDPR ANONYMIZATION COMPLETED ===';
    IF @ExecuteImmediately = 1
    BEGIN
        PRINT 'Total IDs processed: ' + CAST(@processedIds AS NVARCHAR(10));
        PRINT 'Total batches processed: ' + CAST(@totalBatches AS NVARCHAR(10));
        PRINT 'Custom update functions executed: ' + CAST(@customUpdateCount AS NVARCHAR(10));
        PRINT 'Total execution time: ' + CAST(@totalDurationSec AS NVARCHAR(10)) + ' seconds';
        IF @totalBatches > 0
        BEGIN
            DECLARE @avgBatchTime INT = (@totalDurationSec * 1000) / @totalBatches;
            PRINT 'Average time per batch: ' + CAST(@avgBatchTime AS NVARCHAR(10)) + 'ms';
        END;
    END
    ELSE
    BEGIN
        PRINT 'SQL generated for ' + CAST(@totalIds AS NVARCHAR(10)) + ' IDs in ' + CAST(@totalBatches AS NVARCHAR(10)) + ' batches (DRY RUN)';
        PRINT 'Custom update functions discovered: ' + CAST(@customUpdateCount AS NVARCHAR(10));
    END;
    PRINT 'End time: ' + CONVERT(NVARCHAR(19), GETDATE(), 120);
    
    -- Clean up
    IF OBJECT_ID('tempdb..#AllIdsToAnonymize') IS NOT NULL DROP TABLE #AllIdsToAnonymize;
    IF OBJECT_ID('tempdb..#CurrentBatch') IS NOT NULL DROP TABLE #CurrentBatch;
    IF OBJECT_ID('tempdb..#ColumnsToAnonymize') IS NOT NULL DROP TABLE #ColumnsToAnonymize;
    IF OBJECT_ID('tempdb..#CustomUpdateFunctions') IS NOT NULL DROP TABLE #CustomUpdateFunctions;
END;
GO


