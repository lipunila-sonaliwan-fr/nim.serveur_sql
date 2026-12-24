-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
declare @saisie nvarchar(20) = N'50%';
declare @motif nvarchar(60) =
    replace(replace(replace(@saisie, N'\', N'\\'), N'%', N'\%'), N'_', N'\_') + N'%';
select @motif as Motif,
       case when N'50% de remise' like @motif escape N'\' then 'oui' else 'non' end as R1,
       case when N'500 euros' like @motif escape N'\' then 'oui' else 'non' end as R2;
GO
