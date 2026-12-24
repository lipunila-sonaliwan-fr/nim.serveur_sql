-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
alter table dbo.Reclamation alter column ClientId int;
select t.name as Type
from sys.columns c join sys.types t on t.user_type_id = c.user_type_id
where c.object_id = object_id('dbo.Reclamation') and c.name = 'ClientId';
drop table dbo.Reclamation;
GO
