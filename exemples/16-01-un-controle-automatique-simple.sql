-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
create or alter procedure dbo.Exemple_a_revoir @n int as
    select * from dbo.Client with (nolock) where year(Creation) = 2024;
GO
select r.Regle, count(*) as Modules, min(object_name(m.object_id)) as Exemple
from sys.sql_modules m
join (values ('SELECT *',        '%select *%'),
             ('NOLOCK',          '%nolock%'),
             ('CURSEUR',         '%cursor %'),
             ('@@IDENTITY',      '%@@identity%'),
             ('NOT IN (SELECT',  '%not in (select%'),
             ('YEAR(colonne)',   '%where year(%')) r(Regle, Motif)
  on m.definition like r.Motif
group by r.Regle order by r.Regle;
drop procedure dbo.Exemple_a_revoir;
GO
