-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select sum(cast(0.1 as float))         as EnFloat,
       iif(sum(cast(0.1 as float)) = 1, 'égal à 1', 'différent de 1') as Test,
       sum(cast(0.1 as decimal(10,2))) as EnDecimal
from dbo.Nombre where n <= 10;
select cast(10 as money) / 3 * 3             as EnMoney,
       cast(10 as decimal(19,4)) / 3 * 3     as EnDecimal;
GO
