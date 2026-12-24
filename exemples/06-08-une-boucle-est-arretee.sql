-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
with b as (select 1 as n union all select n from b)
select count(*) from b option (maxrecursion 50);
GO
