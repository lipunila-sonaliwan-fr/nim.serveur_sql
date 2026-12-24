-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
declare @j date = '20240217';
select dateadd(day, -1, dateadd(month, datediff(month, 0, @j) + 1, 0)) as Ancienne,
       eomonth(@j)                                 as FinDeMois,
       datefromparts(year(@j), month(@j), 1)       as Debut,
       dateadd(day, 1, eomonth(@j))                as DebutSuivant;
GO
