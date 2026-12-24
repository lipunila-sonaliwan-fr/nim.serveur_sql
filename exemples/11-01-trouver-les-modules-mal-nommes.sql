-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select schema_name(schema_id) + '.' + name as Module, type_desc as Type
from sys.objects
where type in ('P', 'FN', 'IF', 'TF', 'V', 'TR') and name like 'sp[_]%';
GO
