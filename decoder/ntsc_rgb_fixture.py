"""Independent RGB-derived diagnostic colour bars, not broadcast compliance vectors."""
import numpy as np


def bars(count=12,phase=.37,black=7.5):
    # Fixture encodes direct colour differences, independently of decoder matrix.
    colours=.75*np.array([[1,1,1],[1,1,0],[0,1,1],[0,1,0],[1,0,1],[1,0,0],[0,0,1],[0,0,0]],float)
    j=np.arange(910); active=(j>=136)&(j<888)
    choice=np.clip((j-136)*8//752,0,7)
    rgb=np.broadcast_to(colours[choice],(count,910,3)).copy()
    yn=rgb@np.array([.299,.587,.114]); scale=100-black
    y=np.where(active,black+scale*yn,0)
    u=np.where(active,.493*scale*(rgb[:,:,2]-yn),0)
    v=np.where(active,.877*scale*(rgb[:,:,0]-yn),0)
    theta=j[None,:]*np.pi/2+np.arange(count)[:,None]*np.pi+phase
    burst=np.zeros_like(y); burst[:,76:112]=-20*np.sin(theta[:,76:112])
    c=u*np.sin(theta)+v*np.cos(theta)
    composite=y+c+burst
    interior=np.broadcast_to(active,(count,910)).copy()
    for edge in range(9): interior[:,max(0,136+edge*94-40):min(910,136+edge*94+40)]=False
    return dict(rgb=rgb,y=y,c=c,u=u,v=v,composite=composite,interior=interior)
