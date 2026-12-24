-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop view if exists dbo.VueB; drop view if exists dbo.VueA;
GO
create view dbo.VueA as select ClientId, Nom, Ville from dbo.Client;
GO
create view dbo.VueB as select ClientId, Nom from dbo.VueA where Ville = 'Brest';
GO
select v.name as Vue, r.name as Cite
from sys.views v
join sys.sql_modules m on m.object_id = v.object_id
join sys.views r on r.name <> v.name and m.definition like '%' + r.name + '%';
GO
