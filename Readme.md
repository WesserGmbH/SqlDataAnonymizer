# GDPR Anonymization Framework

A comprehensive SQL Server-based framework for anonymizing personal data to comply with GDPR requirements. This system automatically discovers related data through foreign key relationships and custom functions, then anonymizes data in batches while preserving referential integrity.

## Overview

The GDPR Anonymization Framework consists of two main stored procedures that work together to:
- Discover all data related to specific entities (customers, users, etc.)
- Anonymize personal information across multiple tables in a controlled, batched manner
- Support both dry-run testing and live execution
- Provide comprehensive logging and progress tracking

## Core Components

### 1. `gdpr.Anonymize` - Main Anonymization Procedure

The primary stored procedure that orchestrates the entire anonymization process.

**Key Features:**
- **Batch Processing**: Processes records in configurable batches for performance and memory management
- **Dry-Run Mode**: Generate SQL without executing for testing and validation
- **Progress Tracking**: Real-time progress reporting with timing metrics
- **Error Handling**: Comprehensive error handling with transaction rollback
- **Custom Functions**: Automatic discovery and execution of custom anonymization functions

### 2. `gdpr.GetColumns` - Relationship Discovery Procedure

A helper procedure that discovers all tables and columns related to a key entity through various relationship types.

**Relationship Types Supported:**
- **KeyTable**: The primary table containing the entity
- **Inbound**: Tables with foreign keys pointing to the key table
- **Outbound**: Tables referenced by foreign keys from the key table  
- **Manual**: Tables related through custom lookup functions

## Setup and Configuration

### 1. Extended Properties for Column Marking

Mark columns for anonymization using SQL Server extended properties:

```sql
-- Mark a column for anonymization
EXEC sp_addextendedproperty 
    'anonymisationGroup', 
    'schema.table.keycolumn',  -- Reference to the key table/column
    'Schema', 'target_schema',
    'Table', 'target_table', 
    'Column', 'target_column';
```

### 2. Create Anonymization Views

Create views following the naming convention to specify which records should be anonymized:

```sql
-- Example: For schema.Customer.Id, create gdpr.schemaCustomerIdToAnonymize
CREATE VIEW gdpr.schemaCustomerIdToAnonymize AS
SELECT Id 
FROM schema.Customer 
WHERE DeletedDate IS NOT NULL  -- Only anonymize deleted customers
   OR CreatedDate < DATEADD(YEAR, -7, GETDATE());  -- Or very old records
```

### 3. Custom Update Functions (Optional)

Create custom anonymization functions for complex scenarios:

```sql
-- Example: Custom function for updating related audit records
CREATE FUNCTION gdpr.fnAuditLogUpdate(@CustomerId INT)
RETURNS NVARCHAR(MAX)
AS
BEGIN
    RETURN 'UPDATE AuditLog SET Details = ''[ANONYMIZED]'' WHERE CustomerId = ' + CAST(@CustomerId AS NVARCHAR(10));
END;
```

**Function Naming Convention:**
- Update functions: `gdpr.fn[TableName]Update`
- Lookup functions: `gdpr.fn[TableName]RecordsLookup`

## Usage

### Basic Anonymization

```sql
-- Live execution with default batch size
EXEC gdpr.Anonymize 
    @SchemaName = 'dbo',
    @TableName = 'Customer', 
    @KeyColumn = 'Id';
```

### Dry-Run Mode

```sql
-- Generate SQL without executing
DECLARE @GeneratedSQL NVARCHAR(MAX);
EXEC gdpr.Anonymize 
    @SchemaName = 'dbo',
    @TableName = 'Customer', 
    @KeyColumn = 'Id',
    @ExecuteImmediately = 0,  -- Dry-run mode
    @GeneratedSQL = @GeneratedSQL OUTPUT;

PRINT @GeneratedSQL;  -- Review the generated SQL
```

### Custom Batch Size

```sql
-- Process in smaller batches for better performance control
EXEC gdpr.Anonymize 
    @SchemaName = 'dbo',
    @TableName = 'Customer', 
    @KeyColumn = 'Id',
    @BatchSize = 50;  -- Process 50 records per batch
```

## Anonymization Rules

The framework applies intelligent anonymization based on data types:

### String Columns
- **Email addresses**: Converted to `user***@domain.com`
- **Other strings**: Converted to `***`
- **NULL values**: Preserved as NULL

### Date/Time Columns
- **Dates**: Anonymized to January 1st of the same year
- **Times**: Set to `00:00:00`
- **NULL values**: Preserved as NULL

### Numeric Columns
- **Nullable columns**: Set to NULL
- **Non-nullable columns**: Set to 0 or 0.00

### Other Data Types
- **Nullable columns**: Set to NULL
- **Non-nullable columns**: Set to appropriate defaults

## Example Workflow

1. **Identify the key entity** (e.g., Customer table)
2. **Mark columns for anonymization** using extended properties
3. **Create the anonymization view** to specify which records to process
4. **Test with dry-run mode** to validate the generated SQL
5. **Execute live anonymization** in production

```sql
-- 1. Mark columns (run once during setup)
EXEC sp_addextendedproperty 'anonymisationGroup', 'dbo.Customer.Id', 
    'Schema', 'dbo', 'Table', 'Customer', 'Column', 'FirstName';
EXEC sp_addextendedproperty 'anonymisationGroup', 'dbo.Customer.Id', 
    'Schema', 'dbo', 'Table', 'Customer', 'Column', 'LastName';
EXEC sp_addextendedproperty 'anonymisationGroup', 'dbo.Customer.Id', 
    'Schema', 'dbo', 'Table', 'Customer', 'Column', 'Email';

-- 2. Create view (run once during setup)
CREATE VIEW gdpr.dboCustomerIdToAnonymize AS
SELECT Id FROM dbo.Customer WHERE IsDeleted = 1;

-- 3. Test first (recommended)
EXEC gdpr.Anonymize @SchemaName = 'dbo', @TableName = 'Customer', 
    @KeyColumn = 'Id', @ExecuteImmediately = 0;

-- 4. Execute live
EXEC gdpr.Anonymize @SchemaName = 'dbo', @TableName = 'Customer', 
    @KeyColumn = 'Id', @ExecuteImmediately = 1;
```

## Performance Considerations

- **Batch Size**: Start with default (100), adjust based on system performance
- **Indexes**: Ensure proper indexes on key columns and foreign keys
- **Timing**: Run during low-activity periods for large datasets
- **Monitoring**: Use the built-in progress reporting to monitor execution

## Error Handling

The framework includes comprehensive error handling:
- **Transaction rollback** on batch failures
- **Detailed error messages** with context
- **Validation** of table and column existence
- **Graceful handling** of missing views or functions

## Output and Logging

The procedure provides detailed console output including:
- Execution mode (live vs dry-run)
- Total records and batches to process
- Real-time progress with timing
- Custom function discovery and execution
- Final summary with performance metrics

## Security Considerations

- **Permissions**: Requires appropriate database permissions for the target tables
- **Backup**: Always backup data before running live anonymization
- **Testing**: Thoroughly test with dry-run mode before live execution
- **Audit**: The framework logs all operations for audit purposes

## Dependencies

- SQL Server 2016 or later (uses STRING_SPLIT and other modern functions)
- Appropriate database permissions for target schemas
- Extended properties support enabled

## Troubleshooting

### Common Issues

1. **"View does not exist" error**: Create the required view following naming conventions
2. **"No columns found" error**: Add extended properties to mark columns for anonymization
3. **Performance issues**: Reduce batch size or add appropriate indexes
4. **Custom function errors**: Check function naming conventions and return types

### Debugging Tips

- Use dry-run mode to validate SQL generation
- Check extended properties are correctly applied
- Verify view returns expected record count
- Review error messages for specific guidance