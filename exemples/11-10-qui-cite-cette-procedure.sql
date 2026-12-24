-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select object_schema_name(object_id) + '.' + object_name(object_id) as Module
from sys.sql_modules
where definition like '%PortClient%';
GO
