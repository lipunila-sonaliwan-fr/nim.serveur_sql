-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Vrac;
create table dbo.Vrac(Code varchar(10), Valeur int);
select schema_name(t.schema_id) + '.' + t.name as [Table]
from sys.tables t
where t.name in ('Vrac', 'Client', 'Commande', 'Ligne')
  and not exists (select 1 from sys.key_constraints k
                  where k.parent_object_id = t.object_id and k.type = 'PK');
GO
